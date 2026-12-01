# CPU Profile

| Duration | Samples | Interval | Functions |
|----------|---------|----------|----------|
| 19.79s | 17696 | 1.0ms | 1559 |

**Top 10:** `sorted` 10.6%, `backgroundCall` 9.7%, `turnViewFrom` 7.2%, `turnViewFrom` 4.9%, `slice` 4.4%, `freshLayoutArrays` 3.5%, `set` 3.4%, `freshLayoutArrays` 3.2%, `freshLayoutArrays` 3.2%, `turnViewFrom` 2.4%

## Hot Functions (Self Time)

| Self% | Self | Total% | Total | Function | Location |
|------:|-----:|-------:|------:|----------|----------|
| 10.6% | 2.10s | 10.6% | 2.10s | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:913` |
| 9.7% | 1.92s | 9.7% | 1.92s | `backgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11180` |
| 7.2% | 1.43s | 7.2% | 1.43s | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:956` |
| 4.9% | 980.1ms | 5.0% | 990.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:720` |
| 4.4% | 880.0ms | 4.4% | 880.0ms | `slice` | `[native code]` |
| 3.5% | 703.6ms | 3.5% | 703.6ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4072` |
| 3.4% | 689.3ms | 3.4% | 689.3ms | `set` | `[native code]` |
| 3.2% | 641.0ms | 3.2% | 642.0ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4070` |
| 3.2% | 637.0ms | 3.2% | 637.0ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4073` |
| 2.4% | 477.9ms | 2.4% | 477.9ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:958` |
| 2.3% | 474.7ms | 2.3% | 474.7ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:791` |
| 2.0% | 410.3ms | 2.1% | 420.8ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:839` |
| 1.9% | 376.0ms | 1.9% | 376.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:793` |
| 1.3% | 266.2ms | 1.3% | 266.2ms | `copyDataProperties` | `[native code]` |
| 1.2% | 241.2ms | 1.2% | 241.2ms | `subarray` | `[native code]` |
| 0.9% | 184.2ms | 1.0% | 207.4ms | `backgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11182` |
| 0.9% | 181.9ms | 1.6% | 317.3ms | `filter` | `[native code]` |
| 0.7% | 145.1ms | 0.7% | 145.1ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:54` |
| 0.6% | 125.6ms | 0.6% | 125.6ms | `importModule` | `[native code]` |
| 0.5% | 114.2ms | 0.5% | 115.4ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4071` |
| 0.5% | 111.2ms | 0.5% | 111.2ms | `anonymous` | `[native code]` |
| 0.5% | 103.3ms | 1.0% | 197.9ms | `some` | `[native code]` |
| 0.5% | 101.8ms | 0.5% | 101.8ms | `withTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:69` |
| 0.4% | 96.7ms | 0.6% | 136.0ms | `rowEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2946` |
| 0.4% | 79.3ms | 0.6% | 118.8ms | `find` | `[native code]` |
| 0.3% | 72.4ms | 0.3% | 72.4ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:94` |
| 0.3% | 60.8ms | 0.3% | 60.8ms | `messageRunFoldLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:240` |
| 0.2% | 56.8ms | 0.2% | 56.8ms | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.2% | 54.2ms | 0.2% | 54.2ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:622` |
| 0.2% | 53.6ms | 0.2% | 53.6ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.2% | 53.3ms | 19.2% | 3.81s | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:347` |
| 0.2% | 50.5ms | 0.3% | 60.7ms | `isBareAgentText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:22` |
| 0.2% | 45.9ms | 0.2% | 45.9ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:623` |
| 0.2% | 45.5ms | 0.2% | 46.8ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1442` |
| 0.2% | 45.2ms | 0.2% | 46.3ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:549` |
| 0.2% | 44.0ms | 0.2% | 44.0ms | `Set` | `[native code]` |
| 0.2% | 43.1ms | 0.2% | 43.1ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:560` |
| 0.2% | 42.4ms | 0.3% | 66.9ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1648` |
| 0.2% | 42.2ms | 0.2% | 42.2ms | `navigatorLanguages` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/pages/shared/appLanguage.ts` |
| 0.2% | 42.1ms | 0.3% | 73.2ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:212` |
| 0.1% | 38.6ms | 0.1% | 38.6ms | `Date` | `[native code]` |
| 0.1% | 38.5ms | 5.3% | 1.05s | `notedLiveShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3670` |
| 0.1% | 36.4ms | 0.3% | 74.7ms | `hasTimestamp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts:20` |
| 0.1% | 35.9ms | 0.1% | 35.9ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts:38` |
| 0.1% | 35.8ms | 0.1% | 35.8ms | `assign` | `[native code]` |
| 0.1% | 34.0ms | 0.4% | 80.4ms | `turnArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1375` |
| 0.1% | 33.9ms | 0.1% | 33.9ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:298` |
| 0.1% | 33.7ms | 0.1% | 33.7ms | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:586` |
| 0.1% | 32.6ms | 0.9% | 190.7ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:726` |
| 0.1% | 32.5ms | 0.1% | 32.5ms | `note` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowUpdates.ts:19` |
| 0.1% | 32.0ms | 0.1% | 32.0ms | `runParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts:50` |
| 0.1% | 31.9ms | 0.1% | 31.9ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1631` |
| 0.1% | 31.3ms | 0.1% | 34.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11998` |
| 0.1% | 30.8ms | 0.1% | 30.8ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts` |
| 0.1% | 30.1ms | 0.1% | 30.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1549` |
| 0.1% | 30.0ms | 0.1% | 38.3ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4350` |
| 0.1% | 30.0ms | 0.1% | 30.0ms | `statusEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.1% | 29.2ms | 0.2% | 52.9ms | `findIndex` | `[native code]` |
| 0.1% | 28.7ms | 0.1% | 28.7ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:97` |
| 0.1% | 27.9ms | 0.1% | 27.9ms | `parse` | `[native code]` |
| 0.1% | 27.9ms | 0.1% | 27.9ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1606` |
| 0.1% | 27.7ms | 0.1% | 27.7ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:10` |
| 0.1% | 27.4ms | 0.1% | 27.4ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:47` |
| 0.1% | 26.2ms | 0.1% | 26.2ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts` |
| 0.1% | 25.8ms | 0.1% | 25.8ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2360` |
| 0.1% | 24.8ms | 0.1% | 24.8ms | `cloneObject` | `[native code]` |
| 0.1% | 24.7ms | 0.1% | 24.7ms | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:530` |
| 0.1% | 24.5ms | 0.1% | 27.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11951` |
| 0.1% | 24.1ms | 0.1% | 24.1ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:311` |
| 0.1% | 24.1ms | 0.1% | 24.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11912` |
| 0.1% | 22.6ms | 0.1% | 22.6ms | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2016` |
| 0.1% | 22.6ms | 0.1% | 22.6ms | `gridScale` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:119` |
| 0.1% | 22.2ms | 0.2% | 42.4ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1460` |
| 0.1% | 22.0ms | 0.1% | 29.9ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4429` |
| 0.1% | 21.4ms | 0.1% | 21.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11992` |
| 0.1% | 21.3ms | 0.1% | 25.7ms | `sort` | `[native code]` |
| 0.1% | 21.3ms | 0.1% | 21.3ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 0.1% | 21.0ms | 0.1% | 21.0ms | `chunked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:44` |
| 0.1% | 20.9ms | 0.1% | 20.9ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:177` |
| 0.1% | 20.6ms | 0.1% | 24.6ms | `shellCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:8` |
| 0.1% | 20.2ms | 0.1% | 20.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:499` |
| 0.1% | 20.0ms | 0.1% | 20.0ms | `pullRequestRowKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.1% | 19.8ms | 0.2% | 40.5ms | `map` | `[native code]` |
| 0.0% | 19.7ms | 0.6% | 120.8ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4323` |
| 0.0% | 19.6ms | 0.0% | 19.6ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 19.5ms | 0.2% | 47.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4413` |
| 0.0% | 19.5ms | 0.1% | 30.6ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4312` |
| 0.0% | 19.4ms | 0.1% | 21.5ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:517` |
| 0.0% | 19.4ms | 0.2% | 41.3ms | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1904` |
| 0.0% | 19.3ms | 0.0% | 19.3ms | `turnHeaderId` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4170` |
| 0.0% | 19.1ms | 0.0% | 19.1ms | `noteNotRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:128` |
| 0.0% | 19.0ms | 0.0% | 19.0ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1645` |
| 0.0% | 19.0ms | 0.1% | 20.1ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3957` |
| 0.0% | 18.9ms | 0.1% | 19.9ms | `putOrder` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:48` |
| 0.0% | 18.8ms | 0.2% | 47.8ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3787` |
| 0.0% | 18.8ms | 0.0% | 18.8ms | `pageShown` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:18140` |
| 0.0% | 18.7ms | 0.1% | 19.9ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4294` |
| 0.0% | 18.7ms | 0.0% | 18.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 18.7ms | 0.0% | 18.7ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:48` |
| 0.0% | 18.5ms | 0.0% | 18.5ms | `namedIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:879` |
| 0.0% | 18.2ms | 0.0% | 18.2ms | `stringify` | `[native code]` |
| 0.0% | 18.1ms | 0.2% | 54.9ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2295` |
| 0.0% | 17.6ms | 0.0% | 17.6ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:257` |
| 0.0% | 17.6ms | 0.0% | 17.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9917` |
| 0.0% | 17.6ms | 0.6% | 124.4ms | `flatIntoArrayWithCallback` | `[native code]` |
| 0.0% | 17.5ms | 0.1% | 33.5ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10783` |
| 0.0% | 17.2ms | 0.0% | 18.2ms | `replyFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:316` |
| 0.0% | 17.2ms | 0.9% | 192.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3652` |
| 0.0% | 17.1ms | 0.0% | 17.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4315` |
| 0.0% | 17.1ms | 0.0% | 17.1ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9884` |
| 0.0% | 17.0ms | 0.0% | 17.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:955` |
| 0.0% | 17.0ms | 0.0% | 17.0ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:334` |
| 0.0% | 16.9ms | 0.0% | 16.9ms | `storedOverrides` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:76` |
| 0.0% | 16.9ms | 0.0% | 19.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12007` |
| 0.0% | 16.4ms | 0.0% | 16.4ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 16.3ms | 0.0% | 18.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11965` |
| 0.0% | 16.3ms | 0.0% | 16.3ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1644` |
| 0.0% | 16.2ms | 0.1% | 27.2ms | `update` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:37` |
| 0.0% | 16.0ms | 0.0% | 16.0ms | `rowMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:230` |
| 0.0% | 15.7ms | 0.0% | 15.7ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:414` |
| 0.0% | 15.6ms | 0.0% | 15.6ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 15.6ms | 0.0% | 15.6ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:42` |
| 0.0% | 15.5ms | 0.0% | 15.5ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:299` |
| 0.0% | 15.3ms | 0.0% | 15.3ms | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:31` |
| 0.0% | 15.0ms | 0.0% | 15.0ms | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` |
| 0.0% | 15.0ms | 0.0% | 17.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11945` |
| 0.0% | 14.9ms | 0.6% | 127.4ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1608` |
| 0.0% | 14.9ms | 0.0% | 14.9ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:363` |
| 0.0% | 14.8ms | 0.0% | 14.8ms | `settingArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/hostSettings.ts:62` |
| 0.0% | 14.6ms | 0.2% | 43.5ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1511` |
| 0.0% | 14.4ms | 0.0% | 18.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11989` |
| 0.0% | 14.2ms | 0.0% | 18.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11955` |
| 0.0% | 14.2ms | 0.0% | 15.1ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1610` |
| 0.0% | 14.2ms | 0.0% | 14.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10992` |
| 0.0% | 13.7ms | 0.0% | 17.2ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:132` |
| 0.0% | 13.6ms | 0.0% | 13.6ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11947` |
| 0.0% | 13.5ms | 0.0% | 13.5ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:343` |
| 0.0% | 13.4ms | 0.0% | 13.4ms | `markAgentProgressSource` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:106` |
| 0.0% | 13.3ms | 0.5% | 106.5ms | `flatMap` | `[native code]` |
| 0.0% | 13.3ms | 0.0% | 13.3ms | `headsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1935` |
| 0.0% | 13.2ms | 0.0% | 13.2ms | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3480` |
| 0.0% | 13.2ms | 0.0% | 13.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3641` |
| 0.0% | 13.2ms | 0.0% | 13.2ms | `liveLineFrame` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:123` |
| 0.0% | 13.1ms | 0.1% | 37.2ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4583` |
| 0.0% | 13.1ms | 0.0% | 13.1ms | `publishRowSeq` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:104` |
| 0.0% | 13.1ms | 0.0% | 13.1ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:52` |
| 0.0% | 12.9ms | 0.0% | 12.9ms | `withTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:67` |
| 0.0% | 12.9ms | 0.3% | 76.4ms | `agentKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/agentKey.ts:4` |
| 0.0% | 12.5ms | 0.0% | 12.5ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 12.4ms | 0.0% | 12.4ms | `withTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts` |
| 0.0% | 12.4ms | 0.0% | 12.4ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:165` |
| 0.0% | 12.3ms | 0.0% | 13.3ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:46` |
| 0.0% | 12.3ms | 0.1% | 20.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4885` |
| 0.0% | 12.2ms | 0.0% | 12.2ms | `matchAll` | `[native code]` |
| 0.0% | 12.2ms | 0.1% | 27.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:703` |
| 0.0% | 12.2ms | 0.0% | 12.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11183` |
| 0.0% | 12.1ms | 0.0% | 12.1ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4325` |
| 0.0% | 12.1ms | 0.0% | 12.1ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3900` |
| 0.0% | 12.0ms | 0.0% | 13.1ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:144` |
| 0.0% | 12.0ms | 0.0% | 12.0ms | `(module)` | `/tmp/ptb6prof/bench-advance.ts:14` |
| 0.0% | 11.9ms | 0.0% | 13.1ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:517` |
| 0.0% | 11.9ms | 0.0% | 11.9ms | `withSubagentLines` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:441` |
| 0.0% | 11.8ms | 0.1% | 24.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2290` |
| 0.0% | 11.7ms | 0.8% | 172.0ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4403` |
| 0.0% | 11.7ms | 1.2% | 253.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9965` |
| 0.0% | 11.5ms | 0.0% | 11.5ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:309` |
| 0.0% | 11.5ms | 0.0% | 11.5ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts` |
| 0.0% | 11.2ms | 15.4% | 3.05s | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4245` |
| 0.0% | 11.1ms | 0.0% | 11.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1544` |
| 0.0% | 11.1ms | 0.0% | 17.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11922` |
| 0.0% | 11.1ms | 0.0% | 11.1ms | `backgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 11.1ms | 0.0% | 13.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11966` |
| 0.0% | 11.0ms | 0.0% | 15.7ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4435` |
| 0.0% | 11.0ms | 0.0% | 11.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:601` |
| 0.0% | 11.0ms | 0.0% | 13.4ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2606` |
| 0.0% | 11.0ms | 0.0% | 11.0ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:300` |
| 0.0% | 10.9ms | 0.0% | 10.9ms | `includes` | `[native code]` |
| 0.0% | 10.7ms | 0.0% | 11.9ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:210` |
| 0.0% | 10.7ms | 0.0% | 18.2ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:504` |
| 0.0% | 10.7ms | 0.0% | 12.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11928` |
| 0.0% | 10.4ms | 0.0% | 10.4ms | `textFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 10.3ms | 0.1% | 32.5ms | `steeredLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4056` |
| 0.0% | 10.2ms | 0.0% | 10.2ms | `seekReplay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 10.2ms | 0.0% | 15.6ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:31` |
| 0.0% | 10.1ms | 0.0% | 12.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11976` |
| 0.0% | 10.1ms | 0.0% | 14.3ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:187` |
| 0.0% | 10.1ms | 0.1% | 31.7ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4877` |
| 0.0% | 10.0ms | 0.0% | 15.5ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4569` |
| 0.0% | 10.0ms | 0.2% | 58.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4209` |
| 0.0% | 10.0ms | 0.0% | 18.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:948` |
| 0.0% | 10.0ms | 0.0% | 11.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:975` |
| 0.0% | 9.8ms | 0.0% | 9.8ms | `sameIds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:483` |
| 0.0% | 9.7ms | 0.0% | 9.7ms | `get` | `[native code]` |
| 0.0% | 9.7ms | 0.0% | 9.7ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10984` |
| 0.0% | 9.7ms | 0.0% | 9.7ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:634` |
| 0.0% | 9.7ms | 0.0% | 9.7ms | `lineCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 9.3ms | 0.0% | 9.3ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4203` |
| 0.0% | 9.3ms | 0.0% | 9.3ms | `rowAirLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:37` |
| 0.0% | 9.3ms | 0.0% | 9.3ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:120` |
| 0.0% | 9.1ms | 0.1% | 27.3ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4432` |
| 0.0% | 9.0ms | 0.0% | 9.0ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:30` |
| 0.0% | 9.0ms | 41.8% | 8.28s | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:331` |
| 0.0% | 9.0ms | 0.0% | 9.0ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 8.9ms | 0.0% | 10.9ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11943` |
| 0.0% | 8.9ms | 0.0% | 8.9ms | `WeakRef` | `[native code]` |
| 0.0% | 8.9ms | 0.0% | 15.5ms | `wallSpan` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:166` |
| 0.0% | 8.8ms | 0.1% | 24.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1458` |
| 0.0% | 8.8ms | 0.0% | 13.3ms | `withoutDrafts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3580` |
| 0.0% | 8.8ms | 0.0% | 8.8ms | `add` | `[native code]` |
| 0.0% | 8.8ms | 0.0% | 8.8ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:499` |
| 0.0% | 8.8ms | 0.0% | 12.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11977` |
| 0.0% | 8.7ms | 0.0% | 9.9ms | `hasMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:6` |
| 0.0% | 8.7ms | 0.0% | 8.7ms | `finish` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:45` |
| 0.0% | 8.7ms | 0.0% | 8.7ms | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 8.7ms | 0.0% | 8.7ms | `get` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts` |
| 0.0% | 8.6ms | 0.0% | 10.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11997` |
| 0.0% | 8.6ms | 0.0% | 8.6ms | `staysOut` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 8.6ms | 0.0% | 8.6ms | `/(?<![\w/.:#-])([\w-][\w.-]*)\/([\w.-]+)#(\d+)\b/g` | `[native code]` |
| 0.0% | 8.6ms | 0.0% | 11.9ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12021` |
| 0.0% | 8.6ms | 0.0% | 8.6ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3351` |
| 0.0% | 8.5ms | 0.0% | 8.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11887` |
| 0.0% | 8.5ms | 0.0% | 8.5ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:32` |
| 0.0% | 8.5ms | 0.0% | 8.5ms | `clearTimeout` | `[native code]` |
| 0.0% | 8.5ms | 0.0% | 8.5ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1536` |
| 0.0% | 8.4ms | 12.3% | 2.43s | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:842` |
| 0.0% | 8.3ms | 0.0% | 8.3ms | `push` | `[native code]` |
| 0.0% | 8.3ms | 0.0% | 10.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10894` |
| 0.0% | 8.2ms | 0.1% | 22.4ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:167` |
| 0.0% | 8.2ms | 0.0% | 8.2ms | `LINE` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 8.1ms | 0.0% | 8.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9901` |
| 0.0% | 8.1ms | 0.0% | 11.3ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:387` |
| 0.0% | 8.1ms | 0.2% | 43.8ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2792` |
| 0.0% | 8.0ms | 0.0% | 8.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:603` |
| 0.0% | 8.0ms | 0.0% | 9.2ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:205` |
| 0.0% | 8.0ms | 0.0% | 8.0ms | `statusEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2801` |
| 0.0% | 7.9ms | 0.0% | 7.9ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1619` |
| 0.0% | 7.7ms | 0.0% | 7.7ms | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:127` |
| 0.0% | 7.7ms | 0.0% | 10.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:867` |
| 0.0% | 7.7ms | 0.0% | 7.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11973` |
| 0.0% | 7.7ms | 0.0% | 8.8ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1404` |
| 0.0% | 7.7ms | 0.0% | 7.7ms | `liveGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:75` |
| 0.0% | 7.7ms | 0.0% | 10.1ms | `isWorkNarration` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5008` |
| 0.0% | 7.6ms | 0.2% | 50.7ms | `forEach` | `[native code]` |
| 0.0% | 7.6ms | 0.0% | 7.6ms | `markPullRequestActivityVersion` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:434` |
| 0.0% | 7.6ms | 0.0% | 7.6ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:5` |
| 0.0% | 7.6ms | 0.0% | 10.5ms | `renderCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/renderCall.ts:45` |
| 0.0% | 7.5ms | 0.0% | 12.8ms | `retryTargetAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:351` |
| 0.0% | 7.5ms | 0.0% | 8.5ms | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:129` |
| 0.0% | 7.4ms | 0.0% | 7.4ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:95` |
| 0.0% | 7.3ms | 0.0% | 7.3ms | `clear` | `[native code]` |
| 0.0% | 7.3ms | 0.0% | 7.3ms | `(module)` | `/tmp/ptb6prof/bench-advance.ts:12` |
| 0.0% | 7.3ms | 0.1% | 27.6ms | `every` | `[native code]` |
| 0.0% | 7.2ms | 0.0% | 7.2ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:40` |
| 0.0% | 7.1ms | 0.0% | 7.1ms | `publish` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowUpdates.ts:22` |
| 0.0% | 7.0ms | 0.0% | 7.0ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1166` |
| 0.0% | 7.0ms | 0.0% | 7.0ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:909` |
| 0.0% | 7.0ms | 16.2% | 3.22s | `emit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11618` |
| 0.0% | 7.0ms | 1.7% | 346.2ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3945` |
| 0.0% | 7.0ms | 0.0% | 7.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2270` |
| 0.0% | 6.9ms | 0.0% | 6.9ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts` |
| 0.0% | 6.9ms | 0.0% | 10.4ms | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:140` |
| 0.0% | 6.8ms | 0.0% | 6.8ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4938` |
| 0.0% | 6.8ms | 0.0% | 6.8ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:508` |
| 0.0% | 6.8ms | 0.0% | 18.6ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:801` |
| 0.0% | 6.7ms | 0.0% | 6.7ms | `isAnswer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1781` |
| 0.0% | 6.7ms | 0.0% | 6.7ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:201` |
| 0.0% | 6.7ms | 0.0% | 6.7ms | `foldSegments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1947` |
| 0.0% | 6.6ms | 0.0% | 9.0ms | `withRetry` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3716` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:319` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `(unknown)` | `[native code]` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4404` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4423` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `toolDiffs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:22` |
| 0.0% | 6.6ms | 0.1% | 28.0ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:503` |
| 0.0% | 6.5ms | 0.1% | 22.1ms | `isReply` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1870` |
| 0.0% | 6.5ms | 0.0% | 9.6ms | `appendThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:318` |
| 0.0% | 6.5ms | 0.0% | 6.5ms | `MessagePlacement` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts` |
| 0.0% | 6.5ms | 0.0% | 7.5ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10989` |
| 0.0% | 6.5ms | 0.0% | 6.5ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10943` |
| 0.0% | 6.5ms | 0.0% | 6.5ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10060` |
| 0.0% | 6.4ms | 0.0% | 6.4ms | `Map` | `[native code]` |
| 0.0% | 6.4ms | 0.0% | 14.7ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1457` |
| 0.0% | 6.4ms | 0.0% | 6.4ms | `isQuietThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts:28` |
| 0.0% | 6.3ms | 0.0% | 17.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:986` |
| 0.0% | 6.3ms | 0.0% | 6.3ms | `compactPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4454` |
| 0.0% | 6.3ms | 0.0% | 14.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11872` |
| 0.0% | 6.2ms | 0.0% | 19.2ms | `drawsNothing` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2871` |
| 0.0% | 6.2ms | 0.0% | 6.2ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4935` |
| 0.0% | 6.2ms | 0.0% | 6.2ms | `workedHeadGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:261` |
| 0.0% | 6.2ms | 0.0% | 6.2ms | `delete` | `[native code]` |
| 0.0% | 6.2ms | 19.1% | 3.79s | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9893` |
| 0.0% | 6.2ms | 0.0% | 6.2ms | `liveWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 6.2ms | 0.0% | 6.2ms | `noteChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:469` |
| 0.0% | 6.2ms | 0.0% | 7.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10944` |
| 0.0% | 6.1ms | 0.1% | 27.8ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2359` |
| 0.0% | 6.1ms | 0.0% | 7.1ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:149` |
| 0.0% | 6.0ms | 0.0% | 6.0ms | `ownsSlot` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:384` |
| 0.0% | 6.0ms | 0.1% | 23.6ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:303` |
| 0.0% | 5.9ms | 0.0% | 5.9ms | `rowMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:242` |
| 0.0% | 5.9ms | 0.0% | 5.9ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:510` |
| 0.0% | 5.9ms | 0.0% | 5.9ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1011` |
| 0.0% | 5.9ms | 0.0% | 5.9ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:360` |
| 0.0% | 5.9ms | 0.0% | 5.9ms | `isFailed` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:222` |
| 0.0% | 5.9ms | 0.0% | 5.9ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4346` |
| 0.0% | 5.8ms | 0.0% | 5.8ms | `landSteer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11424` |
| 0.0% | 5.8ms | 0.0% | 5.8ms | `readMember` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:71` |
| 0.0% | 5.8ms | 0.0% | 5.8ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:609` |
| 0.0% | 5.7ms | 0.0% | 5.7ms | `turnTotals` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11252` |
| 0.0% | 5.7ms | 0.0% | 5.7ms | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:25` |
| 0.0% | 5.7ms | 0.0% | 17.2ms | `continuationStart` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4243` |
| 0.0% | 5.7ms | 0.1% | 26.9ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:774` |
| 0.0% | 5.7ms | 0.0% | 5.7ms | `markPullRequestCommandVersion` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:437` |
| 0.0% | 5.7ms | 0.9% | 178.3ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4307` |
| 0.0% | 5.7ms | 0.0% | 5.7ms | `drawnTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3650` |
| 0.0% | 5.7ms | 0.0% | 5.7ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2925` |
| 0.0% | 5.7ms | 0.0% | 8.8ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:877` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10876` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `base` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:133` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11023` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `isSubagentGroup` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentRows.ts:107` |
| 0.0% | 5.6ms | 0.0% | 6.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:689` |
| 0.0% | 5.6ms | 1.0% | 214.2ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:386` |
| 0.0% | 5.5ms | 0.0% | 8.9ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2519` |
| 0.0% | 5.5ms | 0.0% | 6.8ms | `withSender` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:401` |
| 0.0% | 5.5ms | 0.1% | 22.5ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:98` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `serialOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:17` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:116` |
| 0.0% | 5.5ms | 0.0% | 9.3ms | `prevDrawnRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2889` |
| 0.0% | 5.5ms | 0.1% | 22.6ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:518` |
| 0.0% | 5.5ms | 0.0% | 7.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11954` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `max` | `[native code]` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `spanTimes` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:83` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:42` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11995` |
| 0.0% | 5.4ms | 0.9% | 187.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1564` |
| 0.0% | 5.4ms | 0.0% | 7.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12003` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `isOwnTurnLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1947` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11021` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `runningCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10874` |
| 0.0% | 5.4ms | 0.0% | 6.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10712` |
| 0.0% | 5.4ms | 0.0% | 7.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12020` |
| 0.0% | 5.3ms | 0.0% | 5.3ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1975` |
| 0.0% | 5.3ms | 0.0% | 5.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2720` |
| 0.0% | 5.3ms | 0.0% | 5.3ms | `promptRecorded` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/handedBack.ts:28` |
| 0.0% | 5.3ms | 0.0% | 5.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2397` |
| 0.0% | 5.3ms | 0.0% | 5.3ms | `withSubagentLines` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:443` |
| 0.0% | 5.3ms | 0.0% | 5.3ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:267` |
| 0.0% | 5.3ms | 0.3% | 66.1ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:258` |
| 0.0% | 5.2ms | 0.0% | 5.2ms | `turnTotals` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11274` |
| 0.0% | 5.2ms | 0.0% | 10.9ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11950` |
| 0.0% | 5.2ms | 0.1% | 24.1ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3917` |
| 0.0% | 5.2ms | 0.0% | 5.2ms | `isRetryablePrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 5.2ms | 0.0% | 8.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10879` |
| 0.0% | 5.2ms | 0.0% | 5.2ms | `noticeOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:66` |
| 0.0% | 5.2ms | 0.0% | 5.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:132` |
| 0.0% | 5.2ms | 0.0% | 6.5ms | `exec` | `[native code]` |
| 0.0% | 5.2ms | 0.0% | 9.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12004` |
| 0.0% | 5.1ms | 0.0% | 5.1ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:139` |
| 0.0% | 5.1ms | 0.0% | 14.8ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:320` |
| 0.0% | 5.1ms | 0.0% | 5.1ms | `latestRunSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 5.1ms | 0.0% | 5.1ms | `pullRequestRowKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:453` |
| 0.0% | 5.1ms | 0.0% | 5.1ms | `unwrap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:231` |
| 0.0% | 5.0ms | 0.0% | 5.0ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:128` |
| 0.0% | 5.0ms | 0.0% | 7.6ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4322` |
| 0.0% | 5.0ms | 0.0% | 5.0ms | `foregroundAgents` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 5.0ms | 0.0% | 8.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:871` |
| 0.0% | 5.0ms | 0.0% | 5.0ms | `promptRecorded` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/handedBack.ts:30` |
| 0.0% | 5.0ms | 0.0% | 5.0ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:208` |
| 0.0% | 4.9ms | 1.7% | 341.6ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4081` |
| 0.0% | 4.9ms | 0.0% | 16.2ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:145` |
| 0.0% | 4.9ms | 0.1% | 25.7ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4210` |
| 0.0% | 4.8ms | 0.0% | 4.8ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10974` |
| 0.0% | 4.8ms | 0.1% | 21.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2694` |
| 0.0% | 4.8ms | 0.0% | 4.8ms | `lateSteersLast` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 4.8ms | 0.0% | 4.8ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:184` |
| 0.0% | 4.8ms | 0.0% | 4.8ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4567` |
| 0.0% | 4.8ms | 0.0% | 4.8ms | `hiddenInBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts:202` |
| 0.0% | 4.8ms | 0.0% | 4.8ms | `footerWorkingGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:308` |
| 0.0% | 4.8ms | 0.0% | 4.8ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `spanTimes` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:84` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `views` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:891` |
| 0.0% | 4.6ms | 0.0% | 11.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11975` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:45` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:374` |
| 0.0% | 4.5ms | 0.0% | 6.5ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4319` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:176` |
| 0.0% | 4.5ms | 0.5% | 110.5ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3972` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `isAgentPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2158` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `harnessIntoStretches` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2185` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:519` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `Symbol` | `[native code]` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12035` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:770` |
| 0.0% | 4.5ms | 0.0% | 8.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2494` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11154` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4996` |
| 0.0% | 4.4ms | 0.0% | 18.4ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4322` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:184` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `keepsOwnRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `/^(?:(?:let me\|i['\u2019]ll\|i will) (?:check\|read\|look\|inspect\|search\|run\|test\|review\|verify\|wait)\|(?:i['\u2019]m \|i am )?(?:checking\|reading\|looking\|inspecting\|searching\|running\|testing\|reviewing\|verifying\|waiting))\b/i` | `[native code]` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `backgroundFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3280` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1515` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10890` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12012` |
| 0.0% | 4.3ms | 0.0% | 5.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9919` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `shape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4951` |
| 0.0% | 4.3ms | 97.8% | 19.37s | `(module)` | `/tmp/ptb6prof/bench-advance.ts:13` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:504` |
| 0.0% | 4.3ms | 0.2% | 45.5ms | `visibleToolItems` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:21` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` |
| 0.0% | 4.3ms | 0.3% | 62.6ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:505` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `shownQueue` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 4.2ms | 0.0% | 5.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10982` |
| 0.0% | 4.2ms | 0.0% | 6.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11988` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `turnFoldStyle` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `opensBackgroundTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2003` |
| 0.0% | 4.2ms | 0.1% | 21.6ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4876` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `pullRequestRowKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:449` |
| 0.0% | 4.2ms | 0.0% | 5.1ms | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:424` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:531` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10682` |
| 0.0% | 4.1ms | 0.0% | 8.4ms | `gridLength` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:5` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `shellCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:7` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `markTranscriptSummaryVersion` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:440` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `deref` | `[native code]` |
| 0.0% | 4.1ms | 0.0% | 8.5ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:502` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9931` |
| 0.0% | 4.1ms | 0.0% | 6.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12006` |
| 0.0% | 4.0ms | 0.0% | 4.0ms | `text` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:39` |
| 0.0% | 4.0ms | 0.5% | 114.3ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:375` |
| 0.0% | 4.0ms | 0.0% | 4.0ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:332` |
| 0.0% | 4.0ms | 0.0% | 9.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2767` |
| 0.0% | 4.0ms | 0.0% | 5.0ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:514` |
| 0.0% | 4.0ms | 0.0% | 4.0ms | `/&&\|\\|\\|\|\$\(\|[;\n&\|()]\|(?:(?:\\[^\s]\|(?!\$\()[^\s;&\|()]))+/g` | `[native code]` |
| 0.0% | 3.9ms | 0.0% | 3.9ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:376` |
| 0.0% | 3.9ms | 0.0% | 3.9ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts` |
| 0.0% | 3.8ms | 0.0% | 3.8ms | `/(?:edit\|write\|patch\|replace\|notebookedit)/` | `[native code]` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:428` |
| 0.0% | 3.6ms | 0.0% | 4.6ms | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4997` |
| 0.0% | 3.6ms | 0.0% | 11.7ms | `ownSteerIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4015` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `views` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 3.6ms | 0.0% | 6.6ms | `steps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4908` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts` |
| 0.0% | 3.6ms | 0.1% | 33.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2440` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:145` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `chunked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:47` |
| 0.0% | 3.6ms | 0.1% | 25.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:974` |
| 0.0% | 3.6ms | 0.0% | 4.6ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4430` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10993` |
| 0.0% | 3.5ms | 0.0% | 16.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:938` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `lastWalkthrough` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/walkthroughModel.ts:156` |
| 0.0% | 3.5ms | 0.0% | 12.4ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:515` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1115` |
| 0.0% | 3.5ms | 1.2% | 238.7ms | `pullRequestRowKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:452` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:170` |
| 0.0% | 3.5ms | 0.0% | 14.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:869` |
| 0.0% | 3.5ms | 0.0% | 4.6ms | `performIteration` | `[native code]` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3350` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `awaitsPermission` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/toolGroups.ts` |
| 0.0% | 3.4ms | 0.0% | 9.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2362` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1105` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10434` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `repliesIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2067` |
| 0.0% | 3.4ms | 0.0% | 7.6ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11990` |
| 0.0% | 3.4ms | 0.0% | 6.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11981` |
| 0.0% | 3.4ms | 0.0% | 7.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11941` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `stopSeesTurnOpen` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9370` |
| 0.0% | 3.4ms | 0.4% | 81.7ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:676` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12024` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:9` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:165` |
| 0.0% | 3.3ms | 0.0% | 5.5ms | `textFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:288` |
| 0.0% | 3.3ms | 0.0% | 4.3ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1113` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:255` |
| 0.0% | 3.3ms | 0.0% | 4.6ms | `visibleToolItems` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:23` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4990` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `replace` | `[native code]` |
| 0.0% | 3.3ms | 0.0% | 13.6ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11915` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 3.3ms | 0.0% | 4.5ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10969` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `markAgent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/perf.ts` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `views` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:916` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `fromEntries` | `[native code]` |
| 0.0% | 3.3ms | 0.0% | 7.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9926` |
| 0.0% | 3.3ms | 0.0% | 19.3ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:96` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:466` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10866` |
| 0.0% | 3.3ms | 0.0% | 9.8ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:727` |
| 0.0% | 3.3ms | 1.3% | 270.5ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:301` |
| 0.0% | 3.3ms | 0.0% | 5.4ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:201` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `noteReplace` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11779` |
| 0.0% | 3.3ms | 0.0% | 16.4ms | `out` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2565` |
| 0.0% | 3.3ms | 0.0% | 15.7ms | `answeringPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1357` |
| 0.0% | 3.2ms | 0.1% | 35.3ms | `cutLongRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts:32` |
| 0.0% | 3.2ms | 0.0% | 4.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9961` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:505` |
| 0.0% | 3.2ms | 0.2% | 43.0ms | `shellCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:138` |
| 0.0% | 3.2ms | 0.0% | 4.4ms | `promptRecorded` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/handedBack.ts:27` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1416` |
| 0.0% | 3.2ms | 0.0% | 4.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:841` |
| 0.0% | 3.2ms | 0.3% | 62.6ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:513` |
| 0.0% | 3.2ms | 9.0% | 1.78s | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1484` |
| 0.0% | 3.2ms | 0.0% | 16.9ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1406` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:400` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2282` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `earlierRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `/^[A-Za-z_]\w*\+?=$/` | `[native code]` |
| 0.0% | 3.2ms | 0.0% | 6.5ms | `noticeUnderFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1956` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:85` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `keepsReplyRoom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2738` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11924` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `setDelivery` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:13081` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1609` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:833` |
| 0.0% | 3.1ms | 0.1% | 23.8ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4572` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3016` |
| 0.0% | 3.1ms | 0.0% | 7.9ms | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:135` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:115` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:377` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `think` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4564` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `bareWorked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `isContinuationFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2939` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2695` |
| 0.0% | 3.1ms | 0.0% | 5.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9950` |
| 0.0% | 3.1ms | 0.0% | 6.6ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4434` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12008` |
| 0.0% | 3.1ms | 0.0% | 4.2ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:29` |
| 0.0% | 3.1ms | 0.0% | 9.7ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:208` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4548` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10447` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `lastWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:153` |
| 0.0% | 3.0ms | 0.0% | 18.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12002` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `carryOpenCalls` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9576` |
| 0.0% | 3.0ms | 0.0% | 6.3ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:301` |
| 0.0% | 3.0ms | 0.0% | 7.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11969` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:621` |
| 0.0% | 3.0ms | 0.0% | 10.9ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2403` |
| 0.0% | 3.0ms | 0.1% | 24.3ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4868` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10373` |
| 0.0% | 3.0ms | 0.0% | 7.3ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:254` |
| 0.0% | 2.9ms | 0.0% | 2.9ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:197` |
| 0.0% | 2.9ms | 0.0% | 2.9ms | `shapedLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3641` |
| 0.0% | 2.9ms | 0.0% | 2.9ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:288` |
| 0.0% | 2.9ms | 0.0% | 2.9ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11991` |
| 0.0% | 2.9ms | 0.0% | 2.9ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3908` |
| 0.0% | 2.5ms | 0.0% | 4.7ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:788` |
| 0.0% | 2.5ms | 0.5% | 109.5ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10996` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11168` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `isArray` | `[native code]` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11861` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1647` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3443` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:191` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `answeringPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1349` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `runningCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4659` |
| 0.0% | 2.4ms | 0.0% | 3.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2667` |
| 0.0% | 2.4ms | 0.0% | 6.6ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2830` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `rowMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 2.4ms | 0.0% | 9.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2472` |
| 0.0% | 2.4ms | 0.5% | 104.7ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:769` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `lastWalkthrough` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/walkthroughModel.ts:159` |
| 0.0% | 2.4ms | 0.0% | 3.6ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2867` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `commandsFromUpdate` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/slashCommands.ts` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:305` |
| 0.0% | 2.4ms | 0.0% | 4.6ms | `promptRoot` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:18130` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `firstDateUnchanged` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.3ms | 0.0% | 4.7ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:728` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `startedTasks` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:18` |
| 0.0% | 2.3ms | 0.3% | 61.4ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:331` |
| 0.0% | 2.3ms | 0.0% | 3.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2724` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `subagentsLeft` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 2.3ms | 0.0% | 3.5ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1411` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:267` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `noteNotRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:129` |
| 0.0% | 2.3ms | 0.0% | 3.4ms | `lateSteersLast` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1823` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1461` |
| 0.0% | 2.3ms | 0.0% | 3.5ms | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:142` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `listGrouped` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/needsYou/asks.ts:110` |
| 0.0% | 2.3ms | 0.0% | 7.6ms | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1903` |
| 0.0% | 2.3ms | 0.7% | 143.7ms | `runIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:126` |
| 0.0% | 2.3ms | 0.0% | 15.1ms | `shownAgentNames` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1997` |
| 0.0% | 2.3ms | 0.5% | 116.5ms | `withSubagentLines` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:448` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:506` |
| 0.0% | 2.3ms | 0.0% | 5.9ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10059` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:349` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11756` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `settleOptimisticPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/queue.ts:547` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `isEditCard` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2770` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `toolDiffs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `has` | `[native code]` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10813` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `isTurnPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:885` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `observeWorking` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 2.3ms | 0.0% | 3.5ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3009` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11153` |
| 0.0% | 2.2ms | 0.0% | 4.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:260` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `wallSpan` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts` |
| 0.0% | 2.2ms | 1.1% | 226.6ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4085` |
| 0.0% | 2.2ms | 0.0% | 6.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5018` |
| 0.0% | 2.2ms | 4.7% | 944.6ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4075` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `notedLiveShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3673` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4927` |
| 0.0% | 2.2ms | 0.6% | 127.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:724` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `hiddenInBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `staysOut` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3405` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `noteChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:465` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4930` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `nativeBefore` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:17297` |
| 0.0% | 2.2ms | 0.0% | 18.6ms | `runIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:127` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5014` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `split` | `[native code]` |
| 0.0% | 2.2ms | 0.0% | 4.4ms | `imagesFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:307` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/composerStatusModel.ts:162` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:275` |
| 0.0% | 2.2ms | 0.0% | 11.5ms | `transcriptLineRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:45` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `emit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11609` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4641` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `stopSeesTurnOpen` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9372` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `senderProven` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:335` |
| 0.0% | 2.2ms | 0.0% | 4.7ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:211` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `lastWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:147` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4858` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `endedBackgroundTurns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3260` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:289` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:41` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11961` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3012` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:181` |
| 0.0% | 2.2ms | 0.0% | 7.8ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10288` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `readMember` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts` |
| 0.0% | 2.2ms | 0.0% | 3.4ms | `pasteRanges` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/promptCollapse.ts:93` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `/~resume-\d+$/` | `[native code]` |
| 0.0% | 2.1ms | 0.1% | 20.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11021` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `isIncomingLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:446` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `withoutReadWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `dropOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:604` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2961` |
| 0.0% | 2.1ms | 0.0% | 3.4ms | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:20` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `githubConnectNeed` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/githubConnect.ts:184` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:56` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 2.1ms | 0.2% | 52.3ms | `hidesEveryCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:30` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:982` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `dropOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:605` |
| 0.0% | 2.1ms | 0.0% | 11.7ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4570` |
| 0.0% | 2.1ms | 0.2% | 51.2ms | `shapeAs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3942` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `turnChangedFiles` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:366` |
| 0.0% | 2.1ms | 0.0% | 3.4ms | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:133` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10891` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:173` |
| 0.0% | 2.1ms | 0.2% | 52.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2590` |
| 0.0% | 2.1ms | 0.0% | 3.2ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3978` |
| 0.0% | 2.1ms | 0.0% | 3.4ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4328` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:507` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11723` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3937` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `readMcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:66` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2963` |
| 0.0% | 2.1ms | 0.0% | 8.5ms | `headsOwnTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4459` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `noteNotRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:127` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10726` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `idleCompactingLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `fromAgent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` |
| 0.0% | 2.1ms | 0.4% | 83.1ms | `settleCompactions` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11444` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10680` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `wokenUnderFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1963` |
| 0.0% | 2.0ms | 0.9% | 190.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:725` |
| 0.0% | 2.0ms | 0.0% | 3.0ms | `cliHost` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:295` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `notedLiveShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3671` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4351` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1144` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:99` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `finish` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:27` |
| 0.0% | 2.0ms | 0.4% | 96.6ms | `pullRequestSourceCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:136` |
| 0.0% | 2.0ms | 0.0% | 14.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11029` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `gapScaleOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/transcriptLook.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:348` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.0ms | 0.0% | 7.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10714` |
| 0.0% | 2.0ms | 0.0% | 11.1ms | `foldsInOrder` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5197` |
| 0.0% | 2.0ms | 0.0% | 8.7ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2992` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2531` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:36` |
| 0.0% | 2.0ms | 0.5% | 113.7ms | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1902` |
| 0.0% | 2.0ms | 0.0% | 2.9ms | `isWorkNarration` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5007` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `keptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:96` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `headsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2546` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4408` |
| 0.0% | 1.9ms | 16.3% | 3.24s | `seekReplay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2251` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:249` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `hatSaysEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:144` |
| 0.0% | 1.9ms | 0.1% | 27.6ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1453` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `livesUnderHeader` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `isAnswer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `footerEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2960` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:387` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `taskGoal` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/goal.ts:65` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:292` |
| 0.0% | 1.9ms | 0.0% | 6.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11946` |
| 0.0% | 1.9ms | 1.1% | 224.8ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:650` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3352` |
| 0.0% | 1.8ms | 0.0% | 2.9ms | `readCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/renderCall.ts:52` |
| 0.0% | 1.8ms | 0.0% | 1.8ms | `end` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts` |
| 0.0% | 1.8ms | 0.0% | 1.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12025` |
| 0.0% | 1.8ms | 0.0% | 1.8ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:563` |
| 0.0% | 1.8ms | 0.0% | 1.8ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1445` |
| 0.0% | 1.8ms | 0.0% | 8.9ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10765` |
| 0.0% | 1.8ms | 0.0% | 4.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11983` |
| 0.0% | 1.8ms | 0.1% | 29.8ms | `parseJSON` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:584` |
| 0.0% | 1.8ms | 0.0% | 1.8ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2310` |
| 0.0% | 1.3ms | 0.2% | 42.1ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:207` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `isCompletedPlumbingTool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/hiddenTools.ts:25` |
| 0.0% | 1.3ms | 0.3% | 77.7ms | `turnFoldStyle` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:69` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `heightAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.3ms | 0.0% | 2.5ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4337` |
| 0.0% | 1.3ms | 0.0% | 3.6ms | `inputPath` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:62` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `citeBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.3ms | 0.0% | 9.8ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3796` |
| 0.0% | 1.3ms | 0.3% | 72.7ms | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:61` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `/^\[from ([^\]\n]{1,110})\]\s+(\S[\s\S]*)$/` | `[native code]` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:981` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:767` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `offerResult` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:58` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `steerDialogueIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5063` |
| 0.0% | 1.3ms | 0.1% | 31.3ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4973` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `tailMidTurnShown` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.2ms | 0.0% | 2.3ms | `turnChangedFiles` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:397` |
| 0.0% | 1.2ms | 0.2% | 54.7ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10947` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4188` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `tailGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `namedFirst` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:909` |
| 0.0% | 1.2ms | 0.0% | 2.3ms | `isStatusRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2748` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:101` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4832` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:259` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `withTailAnswers` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `mcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:56` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2922` |
| 0.0% | 1.2ms | 0.1% | 25.6ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2571` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11894` |
| 0.0% | 1.2ms | 0.0% | 6.9ms | `unwrap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:156` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:864` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:73` |
| 0.0% | 1.2ms | 0.0% | 7.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2930` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:112` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `noticeOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:196` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `/(^\|[ \t;&\|])#.*$/gm` | `[native code]` |
| 0.0% | 1.2ms | 3.1% | 617.8ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3799` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10350` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `offersShown` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/offer/offersShown.ts` |
| 0.0% | 1.2ms | 0.0% | 8.1ms | `mcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:43` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1999` |
| 0.0% | 1.2ms | 0.0% | 8.5ms | `repliesIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2070` |
| 0.0% | 1.2ms | 0.0% | 2.5ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10279` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2551` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `placeSince` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:5280` |
| 0.0% | 1.2ms | 0.0% | 13.4ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4203` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1516` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:695` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `prompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:135` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2867` |
| 0.0% | 1.2ms | 0.0% | 2.3ms | `tool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:488` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:350` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `followWindow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts:69` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `memberOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:171` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isSystemSender` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:62` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4402` |
| 0.0% | 1.2ms | 0.0% | 16.2ms | `livesUnderHeader` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4165` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/wrapUp.ts` |
| 0.0% | 1.2ms | 0.0% | 6.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1406` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceLiveState` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `endsWith` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:333` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4583` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `at` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:392` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `think` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.1% | 26.0ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:499` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `test` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `hidesEveryCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts` |
| 0.0% | 1.2ms | 0.0% | 7.2ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:352` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isWorkNarration` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5006` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `staysOut` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3440` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `toolDiffs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:20` |
| 0.0% | 1.2ms | 0.0% | 4.5ms | `lineCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4678` |
| 0.0% | 1.2ms | 0.0% | 2.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2543` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `laneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneReport.ts:308` |
| 0.0% | 1.2ms | 0.0% | 11.1ms | `visit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:29` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnChangedFiles` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:371` |
| 0.0% | 1.2ms | 0.0% | 15.4ms | `appendThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:317` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `foldedBackgroundIds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts:174` |
| 0.0% | 1.2ms | 0.0% | 13.2ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4578` |
| 0.0% | 1.2ms | 0.0% | 8.5ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9925` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:800` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `nextStepAsk` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/nextStepAsk.ts:80` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3564` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `word` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/senderIdentity.ts` |
| 0.0% | 1.2ms | 3.6% | 714.1ms | `liveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3604` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isLiveLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1881` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:152` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10012` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceLiveState` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9073` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4286` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isDraftCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/toolGroups.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `statusEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2808` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `toLowerCase` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `summaryExtraFolders` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/extraFolders.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:172` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `steerDialogueIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5067` |
| 0.0% | 1.2ms | 0.0% | 15.8ms | `endAssistantSegment` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11599` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2879` |
| 0.0% | 1.2ms | 0.2% | 39.7ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:917` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `keptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:100` |
| 0.0% | 1.2ms | 0.0% | 13.9ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3788` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts` |
| 0.0% | 1.2ms | 0.0% | 2.2ms | `bgDoneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/bgDoneNotice.ts:21` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4380` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceAgentPair` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentPairs.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `splitsFold` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1904` |
| 0.0% | 1.2ms | 0.0% | 2.2ms | `repliesInFold` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1919` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `usageStatsOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/usageStats.ts:57` |
| 0.0% | 1.2ms | 0.0% | 3.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4195` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `background` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:521` |
| 0.0% | 1.2ms | 0.0% | 4.4ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2935` |
| 0.0% | 1.2ms | 0.0% | 3.2ms | `answerAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1797` |
| 0.0% | 1.2ms | 0.0% | 19.7ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2574` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `unsentTaken` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3523` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `hasTimestamp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:12` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isTurnPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:883` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:37` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `receivedAgentMessages` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:192` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `subagentsLeft` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1361` |
| 0.0% | 1.1ms | 0.0% | 14.4ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4300` |
| 0.0% | 1.1ms | 0.0% | 4.4ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2919` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10671` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `continuationStart` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4252` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `editsCard` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3382` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4860` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4223` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `recordedAgentText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:300` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `noteChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:468` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `commandSaid` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/commandActions.ts:1283` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isInteger` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `visit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 1.1ms | 0.0% | 19.0ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4218` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `unwrap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:159` |
| 0.0% | 1.1ms | 0.0% | 2.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10576` |
| 0.0% | 1.1ms | 0.4% | 96.0ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4083` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4441` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `settingArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/hostSettings.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:634` |
| 0.0% | 1.1ms | 0.0% | 7.4ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2663` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `canonicalOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 1.1ms | 0.0% | 4.7ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:647` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:323` |
| 0.0% | 1.1ms | 0.1% | 25.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1554` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `wokenUnderFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.1ms | 0.0% | 2.4ms | `recordedPromptParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/inlinePrompt.ts:181` |
| 0.0% | 1.1ms | 0.0% | 2.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2934` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `latestRunSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4906` |
| 0.0% | 1.1ms | 0.1% | 31.4ms | `outside` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2766` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `canonicalOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:48` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2944` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:38` |
| 0.0% | 1.1ms | 0.0% | 6.2ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4376` |
| 0.0% | 1.1ms | 0.2% | 43.9ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1505` |
| 0.0% | 1.1ms | 0.0% | 5.5ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10729` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `offerResult` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:60` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2215` |
| 0.0% | 1.1ms | 0.0% | 2.1ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4211` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2214` |
| 0.0% | 1.1ms | 0.0% | 9.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10993` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isCodexSleep` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/hiddenTools.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `/(?<!<)<<-?[ \t]*(['"]?)([A-Za-z_]\w*)\1([^\n]*)\n[\s\S]*?\n[ \t]*\2(?=[ \t]*(?:\n\|$))/g` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `keptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:87` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `markAgent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/perf.ts:452` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4361` |
| 0.0% | 1.1ms | 0.1% | 23.7ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:495` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4276` |
| 0.0% | 1.1ms | 0.2% | 46.9ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1504` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `usageLimitsOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/usageLimits.ts:22` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `foldedWithoutWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `resultTokenSplit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/tokenSplit.ts:77` |
| 0.0% | 1.1ms | 0.0% | 2.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1998` |
| 0.0% | 1.1ms | 0.0% | 4.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2719` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3360` |
| 0.0% | 1.1ms | 13.1% | 2.59s | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11895` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11753` |
| 0.0% | 1.1ms | 0.0% | 3.5ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2434` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:952` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `Uint8Array` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `stoppingOpens` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `imagesFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:299` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10667` |
| 0.0% | 1.1ms | 0.0% | 9.9ms | `appendLaneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:596` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2665` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `splice` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9980` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:394` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1969` |
| 0.0% | 1.1ms | 0.0% | 12.3ms | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4624` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnTotals` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11282` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnFoldStyle` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:71` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:403` |
| 0.0% | 1.1ms | 0.0% | 4.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9959` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3336` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1398` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `entries` | `[native code]` |
| 0.0% | 1.1ms | 0.8% | 175.4ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:405` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `gridScale` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2570` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `stopSeesTurnOpen` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:699` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2436` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `compactedSteer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3999` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `headsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1938` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `senderRecord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/senderIdentity.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `startedTasks` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:19` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2988` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `compactPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 6.6ms | `tailGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:392` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isLastFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.1ms | 1.3% | 275.9ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4086` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `/[.!?](?:\s+\|$)/` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4873` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1405` |
| 0.0% | 1.1ms | 0.0% | 4.2ms | `umbrellaSteers` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5202` |
| 0.0% | 1.1ms | 0.0% | 3.4ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:948` |
| 0.0% | 1.1ms | 0.1% | 26.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10953` |
| 0.0% | 1.1ms | 0.1% | 25.8ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:202` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:432` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `endsTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 1.1ms | 0.0% | 16.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2637` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12015` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `boxLength` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `drawsNothing` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11980` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isButtonFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4268` |
| 0.0% | 1.1ms | 0.0% | 2.1ms | `takeChangedProgress` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:91` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2522` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:386` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.1ms | 0.0% | 3.3ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11708` |
| 0.0% | 1.1ms | 0.0% | 2.3ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11758` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:148` |
| 0.0% | 1.1ms | 0.0% | 8.2ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4577` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `resultTokenSplit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/tokenSplit.ts:84` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `end` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:380` |
| 0.0% | 1.1ms | 0.0% | 2.3ms | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2026` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `indexOf` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1724` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:627` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:31` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `clearPlanScope` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/planScopeDriftStore.ts:75` |
| 0.0% | 1.0ms | 0.0% | 12.6ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:998` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11139` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isContinuationFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `stringValue` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:6` |
| 0.0% | 1.0ms | 0.0% | 2.3ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4839` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `trim` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `answeringPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shellCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 1.0ms | 0.0% | 10.5ms | `withoutReadWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3749` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isRetryContinuation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/retryState.ts:189` |
| 0.0% | 1.0ms | 0.0% | 8.6ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4242` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `/(?:^\|[_./:\s])(?:html_)?render(?:\s*\([^)]*\))?$/i` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2898` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `tailMidTurnShown` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:8710` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4422` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `inputIsFresh` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/tokenSplit.ts` |
| 0.0% | 1.0ms | 0.0% | 11.9ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:513` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `continuationStart` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `chatThread` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.0% | 3.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12019` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `compaction` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:611` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `pauseAssistantSegment` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11572` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isAgentPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2156` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10970` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11017` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `toolEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts` |
| 0.0% | 1.0ms | 0.8% | 163.5ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:471` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `ownerRecord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `startedTasks` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:21` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11119` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10599` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `openMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:329` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:444` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `clearPlanScope` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/planScopeDriftStore.ts:76` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `hidesContinuedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4433` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `ownerRecord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:318` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `pauseAssistantSegment` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11571` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `withoutAssignments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:139` |
| 0.0% | 1.0ms | 0.6% | 129.3ms | `nextSeq` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:945` |
| 0.0% | 1.0ms | 0.0% | 3.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1556` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `liveWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3849` |
| 0.0% | 1.0ms | 0.0% | 3.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10492` |
| 0.0% | 1.0ms | 0.0% | 3.3ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11161` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `text` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/bgDoneNotice.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isBeforeFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2740` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `withRecipient` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 1.0ms | 0.1% | 26.6ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2439` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `noticeRowText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:395` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `/\s+/` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 3.0ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:199` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `withTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:66` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `promptCountAwaited` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:16714` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isStepRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2021` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeAs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:332` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:254` |
| 0.0% | 1.0ms | 0.0% | 2.0ms | `unwrap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:157` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `landSteer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `laneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneReport.ts:318` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isEditCard` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.0ms | 0.0% | 4.5ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:287` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `placeSince` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:177` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `ChatSource` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rows/chatSource.ts` |
| 0.0% | 1.0ms | 19.3% | 3.83s | `seekReplay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2242` |
| 0.0% | 1.0ms | 0.2% | 43.3ms | `startOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:33` |
| 0.0% | 1.0ms | 0.0% | 2.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2712` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `usageStatsOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/usageStats.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `visit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:300` |
| 0.0% | 1.0ms | 0.2% | 42.3ms | `foldSegments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1966` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isPlumbingCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/hiddenTools.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:449` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `opensBackgroundTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.0ms | 10.8% | 2.14s | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11151` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isStatusKind` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2759` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10510` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `imagesFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:298` |
| 0.0% | 1.0ms | 0.1% | 24.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2694` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `footerAfter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 1.0ms | 0.3% | 75.7ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2435` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `/"(?:[^"\\]\|\\.)*"\|'[^']*'/g` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:570` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:253` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `stopSeesTurnOpen` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9371` |
| 0.0% | 1.0ms | 0.0% | 7.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10347` |
| 0.0% | 1.0ms | 0.2% | 51.9ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:169` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `permissionModes` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/permissionModes.ts:21` |
| 0.0% | 1.0ms | 0.0% | 2.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1973` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10976` |
| 0.0% | 1.0ms | 0.1% | 24.5ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3948` |
| 0.0% | 1.0ms | 0.1% | 25.5ms | `incomingPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:366` |
| 0.0% | 1.0ms | 0.0% | 3.3ms | `carryOpenCalls` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9577` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11755` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:562` |
| 0.0% | 1.0ms | 0.0% | 4.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4256` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3369` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 1.0ms | 0.0% | 19.2ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:187` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10995` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4418` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `idleCompactingLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4433` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `rowGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:288` |
| 0.0% | 1.0ms | 0.2% | 44.3ms | `startedTasks` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:22` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isReceivedLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:44` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `footerEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `continuationStart` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4242` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:345` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `dropOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:589` |
| 0.0% | 1.0ms | 0.0% | 2.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12011` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `steeredAsk` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2039` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:144` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3914` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `endAssistantSegment` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:282` |
| 0.0% | 1.0ms | 0.0% | 1.9ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11930` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `earlierRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4828` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2699` |
| 0.0% | 1.0ms | 0.0% | 6.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10942` |
| 0.0% | 1.0ms | 0.3% | 78.4ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:919` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11882` |
| 0.0% | 1.0ms | 0.0% | 5.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:963` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `afterSends` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4495` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `MessagePlacement` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:18` |
| 0.0% | 1.0ms | 0.0% | 4.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11940` |
| 0.0% | 999us | 0.0% | 999us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2291` |
| 0.0% | 998us | 0.0% | 998us | `observeWorking` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11628` |
| 0.0% | 998us | 0.0% | 3.3ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:305` |
| 0.0% | 997us | 0.0% | 997us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1547` |
| 0.0% | 995us | 0.0% | 995us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4843` |
| 0.0% | 994us | 0.0% | 994us | `chatThread` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:8791` |
| 0.0% | 994us | 0.0% | 994us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts` |
| 0.0% | 993us | 0.0% | 993us | `withTailAnswers` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3224` |
| 0.0% | 990us | 0.0% | 990us | `markRecovered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 989us | 0.0% | 989us | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:419` |
| 0.0% | 987us | 0.0% | 987us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10640` |
| 0.0% | 986us | 0.0% | 3.2ms | `sameUsageStats` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/usageStats.ts:86` |
| 0.0% | 985us | 0.0% | 985us | `serialOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts` |
| 0.0% | 982us | 0.0% | 982us | `sessionEntryList` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11633` |
| 0.0% | 979us | 0.0% | 979us | `Float64Array` | `[native code]` |
| 0.0% | 978us | 0.0% | 978us | `foldedBackgroundIds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 977us | 0.0% | 977us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4910` |
| 0.0% | 976us | 0.0% | 976us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5015` |
| 0.0% | 975us | 0.0% | 975us | `settingsAskCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/githubConnect.ts` |
| 0.0% | 972us | 0.0% | 972us | `afterSends` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 972us | 0.0% | 972us | `autoResumeAttempt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/autoResumeStatus.ts:11` |
| 0.0% | 971us | 0.0% | 971us | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4552` |
| 0.0% | 970us | 0.0% | 970us | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:62` |
| 0.0% | 970us | 0.0% | 970us | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4629` |
| 0.0% | 970us | 0.0% | 7.2ms | `workedHeadGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:265` |
| 0.0% | 970us | 0.0% | 970us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10836` |
| 0.0% | 969us | 0.0% | 969us | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:426` |
| 0.0% | 968us | 0.0% | 15.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2309` |
| 0.0% | 968us | 0.0% | 12.4ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:322` |
| 0.0% | 968us | 0.0% | 968us | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:320` |
| 0.0% | 967us | 0.0% | 967us | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2068` |
| 0.0% | 966us | 0.0% | 6.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2549` |
| 0.0% | 966us | 0.0% | 966us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10746` |
| 0.0% | 965us | 0.0% | 965us | `lastWalkthrough` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/walkthroughModel.ts` |
| 0.0% | 963us | 0.1% | 24.7ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4191` |
| 0.0% | 963us | 0.0% | 963us | `turnStopCause` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 962us | 0.0% | 962us | `staysOut` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3403` |
| 0.0% | 962us | 0.0% | 962us | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:78` |
| 0.0% | 961us | 0.2% | 45.9ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10380` |
| 0.0% | 961us | 0.1% | 32.9ms | `mcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:54` |
| 0.0% | 960us | 0.0% | 960us | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts` |
| 0.0% | 959us | 0.0% | 959us | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:559` |
| 0.0% | 957us | 0.1% | 22.5ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2402` |
| 0.0% | 957us | 0.0% | 957us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9906` |
| 0.0% | 957us | 0.2% | 57.6ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3787` |
| 0.0% | 955us | 0.0% | 955us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10694` |
| 0.0% | 955us | 0.0% | 955us | `out` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 955us | 0.0% | 955us | `showsTimestamp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts` |
| 0.0% | 954us | 0.0% | 2.1ms | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:18` |
| 0.0% | 953us | 0.0% | 2.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:800` |
| 0.0% | 953us | 0.0% | 953us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/perf.ts:330` |
| 0.0% | 952us | 0.0% | 952us | `headsOwnTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 952us | 0.0% | 952us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11726` |
| 0.0% | 952us | 0.0% | 952us | `view` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rows/chatSource.ts` |
| 0.0% | 949us | 0.0% | 949us | `renderCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/renderCall.ts:46` |
| 0.0% | 948us | 1.6% | 321.6ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:914` |
| 0.0% | 948us | 0.0% | 948us | `isLineRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 947us | 0.0% | 947us | `liveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 942us | 0.0% | 3.1ms | `isIncomingRunLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2867` |
| 0.0% | 942us | 0.0% | 942us | `relayEnvelope` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/relayEnvelope.ts:37` |
| 0.0% | 939us | 0.0% | 939us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1463` |
| 0.0% | 939us | 0.0% | 939us | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:342` |
| 0.0% | 938us | 0.0% | 938us | `isCompletedPlumbingTool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/hiddenTools.ts` |
| 0.0% | 936us | 0.0% | 936us | `appendLaneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts` |
| 0.0% | 934us | 0.0% | 5.7ms | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:348` |
| 0.0% | 933us | 0.0% | 933us | `startedTasks` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:20` |
| 0.0% | 933us | 0.0% | 933us | `get` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts:28` |
| 0.0% | 932us | 0.0% | 932us | `readMember` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:98` |
| 0.0% | 932us | 0.0% | 932us | ````/\?\|```\|~~~\|\n\s*\n\|^\s*(?:[-*+]\|\d+[.)])\s\|\]\(\|https?:\/\//m```` | `[native code]` |
| 0.0% | 931us | 0.0% | 931us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10742` |
| 0.0% | 931us | 0.0% | 931us | `foldedRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:193` |
| 0.0% | 927us | 0.0% | 4.4ms | `sinceAboveWorked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1659` |
| 0.0% | 927us | 0.0% | 6.1ms | `incomingPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:352` |
| 0.0% | 926us | 0.0% | 3.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:21` |
| 0.0% | 926us | 0.0% | 5.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10889` |
| 0.0% | 925us | 0.0% | 925us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:719` |
| 0.0% | 924us | 0.0% | 2.0ms | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:128` |
| 0.0% | 924us | 0.0% | 2.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2717` |
| 0.0% | 922us | 0.0% | 19.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2481` |
| 0.0% | 922us | 0.0% | 922us | `isStatusKind` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2762` |
| 0.0% | 920us | 0.0% | 11.0ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4203` |
| 0.0% | 919us | 0.0% | 919us | `sentByChief` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:667` |
| 0.0% | 918us | 0.0% | 918us | `namedIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 918us | 0.0% | 3.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1977` |
| 0.0% | 917us | 0.0% | 917us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:243` |
| 0.0% | 917us | 0.0% | 917us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11918` |
| 0.0% | 917us | 0.0% | 917us | `steeredAsk` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 917us | 0.1% | 24.0ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4194` |
| 0.0% | 916us | 0.0% | 6.5ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3968` |
| 0.0% | 916us | 0.0% | 916us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts:180` |
| 0.0% | 916us | 0.0% | 916us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10945` |
| 0.0% | 915us | 0.0% | 915us | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:126` |
| 0.0% | 912us | 0.1% | 29.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11942` |
| 0.0% | 910us | 0.1% | 37.4ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3935` |
| 0.0% | 909us | 0.0% | 909us | `getTime` | `[native code]` |
| 0.0% | 907us | 0.0% | 907us | `harnessIntoStretches` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 907us | 0.0% | 907us | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4324` |
| 0.0% | 906us | 0.0% | 906us | `harnessIntoStretches` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2186` |
| 0.0% | 905us | 0.0% | 1.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11893` |
| 0.0% | 899us | 0.0% | 899us | `isQuietThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts` |
| 0.0% | 898us | 0.0% | 898us | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:48` |
| 0.0% | 895us | 0.0% | 895us | `/\.{3,}\|\u2026/g` | `[native code]` |
| 0.0% | 893us | 0.0% | 893us | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:349` |
| 0.0% | 893us | 0.2% | 53.3ms | `joins` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:265` |
| 0.0% | 888us | 0.0% | 15.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3361` |
| 0.0% | 880us | 0.0% | 880us | `answeredInChat` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9709` |

## Call Tree (Total Time)

| Total% | Total | Self% | Self | Function | Location |
|-------:|------:|------:|-----:|----------|----------|
| 97.8% | 19.37s | 0.0% | 4.3ms | `(module)` | `/tmp/ptb6prof/bench-advance.ts:13` |
| 41.8% | 8.28s | 0.0% | 9.0ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:331` |
| 35.8% | 7.09s | 0.0% | 0us | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:323` |
| 19.3% | 3.83s | 0.0% | 1.0ms | `seekReplay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2242` |
| 19.2% | 3.81s | 0.2% | 53.3ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:347` |
| 19.1% | 3.79s | 0.0% | 6.2ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9893` |
| 16.3% | 3.24s | 0.0% | 1.9ms | `seekReplay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2251` |
| 16.2% | 3.22s | 0.0% | 7.0ms | `emit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11618` |
| 15.4% | 3.05s | 0.0% | 11.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4245` |
| 13.1% | 2.59s | 0.0% | 1.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11895` |
| 12.3% | 2.43s | 0.0% | 8.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:842` |
| 10.9% | 2.17s | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11046` |
| 10.8% | 2.14s | 0.0% | 1.0ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11151` |
| 10.6% | 2.10s | 10.6% | 2.10s | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:913` |
| 9.7% | 1.92s | 9.7% | 1.92s | `backgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11180` |
| 9.0% | 1.78s | 0.0% | 3.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1484` |
| 7.2% | 1.43s | 7.2% | 1.43s | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:956` |
| 5.3% | 1.05s | 0.1% | 38.5ms | `notedLiveShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3670` |
| 5.0% | 990.4ms | 4.9% | 980.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:720` |
| 4.7% | 944.6ms | 0.0% | 2.2ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4075` |
| 4.4% | 880.0ms | 4.4% | 880.0ms | `slice` | `[native code]` |
| 3.6% | 714.1ms | 0.0% | 1.2ms | `liveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3604` |
| 3.5% | 703.6ms | 3.5% | 703.6ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4072` |
| 3.4% | 689.3ms | 3.4% | 689.3ms | `set` | `[native code]` |
| 3.2% | 642.0ms | 3.2% | 641.0ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4070` |
| 3.2% | 637.0ms | 3.2% | 637.0ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4073` |
| 3.1% | 617.8ms | 0.0% | 1.2ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3799` |
| 2.4% | 477.9ms | 2.4% | 477.9ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:958` |
| 2.3% | 474.7ms | 2.3% | 474.7ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:791` |
| 2.1% | 420.8ms | 2.0% | 410.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:839` |
| 1.9% | 376.0ms | 1.9% | 376.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:793` |
| 1.8% | 374.5ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:723` |
| 1.7% | 346.2ms | 0.0% | 7.0ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3945` |
| 1.7% | 341.6ms | 0.0% | 4.9ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4081` |
| 1.6% | 321.6ms | 0.0% | 948us | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:914` |
| 1.6% | 317.3ms | 0.9% | 181.9ms | `filter` | `[native code]` |
| 1.3% | 275.9ms | 0.0% | 1.1ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4086` |
| 1.3% | 270.5ms | 0.0% | 3.3ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:301` |
| 1.3% | 266.2ms | 1.3% | 266.2ms | `copyDataProperties` | `[native code]` |
| 1.2% | 253.3ms | 0.0% | 11.7ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9965` |
| 1.2% | 241.2ms | 1.2% | 241.2ms | `subarray` | `[native code]` |
| 1.2% | 238.7ms | 0.0% | 3.5ms | `pullRequestRowKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:452` |
| 1.1% | 233.6ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11034` |
| 1.1% | 226.6ms | 0.0% | 2.2ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4085` |
| 1.1% | 224.8ms | 0.0% | 1.9ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:650` |
| 1.0% | 214.2ms | 0.0% | 5.6ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:386` |
| 1.0% | 209.7ms | 0.0% | 0us | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:423` |
| 1.0% | 207.4ms | 0.9% | 184.2ms | `backgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11182` |
| 1.0% | 197.9ms | 0.5% | 103.3ms | `some` | `[native code]` |
| 0.9% | 192.7ms | 0.0% | 0us | `notedLiveShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3675` |
| 0.9% | 192.7ms | 0.0% | 17.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3652` |
| 0.9% | 191.2ms | 0.0% | 0us | `nextSeq` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:944` |
| 0.9% | 190.7ms | 0.1% | 32.6ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:726` |
| 0.9% | 190.5ms | 0.0% | 2.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:725` |
| 0.9% | 187.1ms | 0.0% | 5.4ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1564` |
| 0.9% | 178.3ms | 0.0% | 5.7ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4307` |
| 0.8% | 175.4ms | 0.0% | 1.1ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:405` |
| 0.8% | 174.3ms | 0.0% | 0us | `cachedToolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:358` |
| 0.8% | 172.0ms | 0.0% | 11.7ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4403` |
| 0.8% | 163.5ms | 0.0% | 1.0ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:471` |
| 0.7% | 145.1ms | 0.7% | 145.1ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:54` |
| 0.7% | 143.7ms | 0.0% | 2.3ms | `runIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:126` |
| 0.6% | 136.0ms | 0.4% | 96.7ms | `rowEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2946` |
| 0.6% | 133.7ms | 0.0% | 0us | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:332` |
| 0.6% | 129.3ms | 0.0% | 1.0ms | `nextSeq` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:945` |
| 0.6% | 127.4ms | 0.0% | 14.9ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1608` |
| 0.6% | 127.2ms | 0.0% | 2.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:724` |
| 0.6% | 125.6ms | 0.6% | 125.6ms | `importModule` | `[native code]` |
| 0.6% | 125.6ms | 0.0% | 0us | `(module)` | `/tmp/ptb6prof/bench-advance.ts:2` |
| 0.6% | 124.4ms | 0.0% | 17.6ms | `flatIntoArrayWithCallback` | `[native code]` |
| 0.6% | 120.8ms | 0.0% | 19.7ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4323` |
| 0.6% | 118.8ms | 0.4% | 79.3ms | `find` | `[native code]` |
| 0.5% | 116.5ms | 0.0% | 2.3ms | `withSubagentLines` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:448` |
| 0.5% | 115.4ms | 0.5% | 114.2ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4071` |
| 0.5% | 114.3ms | 0.0% | 4.0ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:375` |
| 0.5% | 113.7ms | 0.0% | 2.0ms | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1902` |
| 0.5% | 113.6ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10600` |
| 0.5% | 111.2ms | 0.5% | 111.2ms | `anonymous` | `[native code]` |
| 0.5% | 111.2ms | 0.0% | 0us | `bound require` | `[native code]` |
| 0.5% | 111.2ms | 0.0% | 0us | `(anonymous)` | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-26990c5760/real/webviews/node_modules/react/index.js:6` |
| 0.5% | 111.2ms | 0.0% | 0us | `require` | `[native code]` |
| 0.5% | 110.5ms | 0.0% | 4.5ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3972` |
| 0.5% | 109.5ms | 0.0% | 2.5ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10996` |
| 0.5% | 106.5ms | 0.0% | 13.3ms | `flatMap` | `[native code]` |
| 0.5% | 104.7ms | 0.0% | 2.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:769` |
| 0.5% | 101.8ms | 0.5% | 101.8ms | `withTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:69` |
| 0.4% | 96.6ms | 0.0% | 0us | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:199` |
| 0.4% | 96.6ms | 0.0% | 2.0ms | `pullRequestSourceCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:136` |
| 0.4% | 96.0ms | 0.0% | 1.1ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4083` |
| 0.4% | 83.1ms | 0.0% | 2.1ms | `settleCompactions` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11444` |
| 0.4% | 81.7ms | 0.0% | 0us | `(module)` | `/tmp/ptb6prof/bench-advance.ts:5` |
| 0.4% | 81.7ms | 0.0% | 3.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:676` |
| 0.4% | 80.4ms | 0.1% | 34.0ms | `turnArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1375` |
| 0.3% | 78.4ms | 0.0% | 1.0ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:919` |
| 0.3% | 77.7ms | 0.0% | 1.3ms | `turnFoldStyle` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:69` |
| 0.3% | 76.4ms | 0.0% | 12.9ms | `agentKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/agentKey.ts:4` |
| 0.3% | 76.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10909` |
| 0.3% | 75.7ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2435` |
| 0.3% | 74.7ms | 0.1% | 36.4ms | `hasTimestamp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts:20` |
| 0.3% | 73.2ms | 0.2% | 42.1ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:212` |
| 0.3% | 72.7ms | 0.0% | 1.3ms | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:61` |
| 0.3% | 72.4ms | 0.3% | 72.4ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:94` |
| 0.3% | 66.9ms | 0.2% | 42.4ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1648` |
| 0.3% | 66.1ms | 0.0% | 5.3ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:258` |
| 0.3% | 62.6ms | 0.0% | 3.2ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:513` |
| 0.3% | 62.6ms | 0.0% | 4.3ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:505` |
| 0.3% | 61.8ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10664` |
| 0.3% | 61.4ms | 0.0% | 2.3ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:331` |
| 0.3% | 60.8ms | 0.3% | 60.8ms | `messageRunFoldLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:240` |
| 0.3% | 60.7ms | 0.2% | 50.5ms | `isBareAgentText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:22` |
| 0.2% | 58.0ms | 0.0% | 10.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4209` |
| 0.2% | 57.6ms | 0.0% | 957us | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3787` |
| 0.2% | 56.8ms | 0.2% | 56.8ms | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.2% | 54.9ms | 0.0% | 18.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2295` |
| 0.2% | 54.7ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10947` |
| 0.2% | 54.2ms | 0.2% | 54.2ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:622` |
| 0.2% | 53.6ms | 0.2% | 53.6ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.2% | 53.3ms | 0.0% | 893us | `joins` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:265` |
| 0.2% | 53.3ms | 0.0% | 0us | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:270` |
| 0.2% | 52.9ms | 0.1% | 29.2ms | `findIndex` | `[native code]` |
| 0.2% | 52.3ms | 0.0% | 2.1ms | `hidesEveryCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:30` |
| 0.2% | 52.0ms | 0.0% | 2.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2590` |
| 0.2% | 51.9ms | 0.0% | 1.0ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:169` |
| 0.2% | 51.2ms | 0.0% | 2.1ms | `shapeAs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3942` |
| 0.2% | 50.7ms | 0.0% | 7.6ms | `forEach` | `[native code]` |
| 0.2% | 47.8ms | 0.0% | 18.8ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3787` |
| 0.2% | 47.1ms | 0.0% | 19.5ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4413` |
| 0.2% | 46.9ms | 0.0% | 1.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1504` |
| 0.2% | 46.8ms | 0.2% | 45.5ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1442` |
| 0.2% | 46.3ms | 0.2% | 45.2ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:549` |
| 0.2% | 46.2ms | 0.0% | 0us | `dated` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4553` |
| 0.2% | 45.9ms | 0.0% | 961us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10380` |
| 0.2% | 45.9ms | 0.2% | 45.9ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:623` |
| 0.2% | 45.5ms | 0.0% | 4.3ms | `visibleToolItems` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:21` |
| 0.2% | 44.3ms | 0.0% | 1.0ms | `startedTasks` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:22` |
| 0.2% | 44.0ms | 0.2% | 44.0ms | `Set` | `[native code]` |
| 0.2% | 43.9ms | 0.0% | 1.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1505` |
| 0.2% | 43.9ms | 0.0% | 0us | `member` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:66` |
| 0.2% | 43.8ms | 0.0% | 8.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2792` |
| 0.2% | 43.5ms | 0.0% | 14.6ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1511` |
| 0.2% | 43.3ms | 0.0% | 1.0ms | `startOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:33` |
| 0.2% | 43.1ms | 0.2% | 43.1ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:560` |
| 0.2% | 43.0ms | 0.0% | 3.2ms | `shellCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:138` |
| 0.2% | 42.4ms | 0.1% | 22.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1460` |
| 0.2% | 42.3ms | 0.0% | 1.0ms | `foldSegments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1966` |
| 0.2% | 42.3ms | 0.0% | 0us | `subsessionCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/subsessionCalls.ts:71` |
| 0.2% | 42.2ms | 0.0% | 0us | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts:57` |
| 0.2% | 42.2ms | 0.0% | 0us | `paneLanguage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts:50` |
| 0.2% | 42.2ms | 0.2% | 42.2ms | `navigatorLanguages` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/pages/shared/appLanguage.ts` |
| 0.2% | 42.1ms | 0.0% | 1.3ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:207` |
| 0.2% | 41.3ms | 0.0% | 19.4ms | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1904` |
| 0.2% | 40.5ms | 0.1% | 19.8ms | `map` | `[native code]` |
| 0.2% | 39.7ms | 0.0% | 1.2ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:917` |
| 0.1% | 39.2ms | 0.0% | 0us | `keepsRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4885` |
| 0.1% | 38.6ms | 0.1% | 38.6ms | `Date` | `[native code]` |
| 0.1% | 38.3ms | 0.1% | 30.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4350` |
| 0.1% | 37.4ms | 0.0% | 910us | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3935` |
| 0.1% | 37.2ms | 0.0% | 13.1ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4583` |
| 0.1% | 35.9ms | 0.1% | 35.9ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts:38` |
| 0.1% | 35.8ms | 0.1% | 35.8ms | `assign` | `[native code]` |
| 0.1% | 35.3ms | 0.0% | 3.2ms | `cutLongRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts:32` |
| 0.1% | 34.8ms | 0.0% | 0us | `agentRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:108` |
| 0.1% | 34.7ms | 0.0% | 0us | `answerAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1807` |
| 0.1% | 34.5ms | 0.1% | 31.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11998` |
| 0.1% | 33.9ms | 0.1% | 33.9ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:298` |
| 0.1% | 33.7ms | 0.1% | 33.7ms | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:586` |
| 0.1% | 33.5ms | 0.0% | 17.5ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10783` |
| 0.1% | 33.3ms | 0.0% | 3.6ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2440` |
| 0.1% | 32.9ms | 0.0% | 961us | `mcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:54` |
| 0.1% | 32.5ms | 0.0% | 10.3ms | `steeredLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4056` |
| 0.1% | 32.5ms | 0.1% | 32.5ms | `note` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowUpdates.ts:19` |
| 0.1% | 32.5ms | 0.0% | 0us | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:335` |
| 0.1% | 32.5ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10884` |
| 0.1% | 32.0ms | 0.1% | 32.0ms | `runParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts:50` |
| 0.1% | 31.9ms | 0.1% | 31.9ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1631` |
| 0.1% | 31.7ms | 0.0% | 10.1ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4877` |
| 0.1% | 31.7ms | 0.0% | 0us | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:27` |
| 0.1% | 31.4ms | 0.0% | 1.1ms | `outside` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2766` |
| 0.1% | 31.3ms | 0.0% | 1.3ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4973` |
| 0.1% | 30.8ms | 0.1% | 30.8ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts` |
| 0.1% | 30.6ms | 0.0% | 19.5ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4312` |
| 0.1% | 30.3ms | 0.0% | 0us | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:853` |
| 0.1% | 30.1ms | 0.1% | 30.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1549` |
| 0.1% | 30.0ms | 0.1% | 30.0ms | `statusEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.1% | 29.9ms | 0.1% | 22.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4429` |
| 0.1% | 29.8ms | 0.0% | 1.8ms | `parseJSON` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:584` |
| 0.1% | 29.8ms | 0.0% | 0us | `readMcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:69` |
| 0.1% | 29.7ms | 0.0% | 912us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11942` |
| 0.1% | 28.9ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10678` |
| 0.1% | 28.7ms | 0.0% | 0us | `note` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4555` |
| 0.1% | 28.7ms | 0.1% | 28.7ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:97` |
| 0.1% | 28.0ms | 0.0% | 6.6ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:503` |
| 0.1% | 27.9ms | 0.0% | 0us | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:202` |
| 0.1% | 27.9ms | 0.1% | 27.9ms | `parse` | `[native code]` |
| 0.1% | 27.9ms | 0.1% | 27.9ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1606` |
| 0.1% | 27.8ms | 0.0% | 6.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2359` |
| 0.1% | 27.8ms | 0.1% | 24.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11951` |
| 0.1% | 27.7ms | 0.1% | 27.7ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:10` |
| 0.1% | 27.6ms | 0.0% | 1.9ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1453` |
| 0.1% | 27.6ms | 0.0% | 7.3ms | `every` | `[native code]` |
| 0.1% | 27.5ms | 0.0% | 0us | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4998` |
| 0.1% | 27.4ms | 0.1% | 27.4ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:47` |
| 0.1% | 27.4ms | 0.0% | 12.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:703` |
| 0.1% | 27.3ms | 0.0% | 9.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4432` |
| 0.1% | 27.2ms | 0.0% | 16.2ms | `update` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:37` |
| 0.1% | 26.9ms | 0.0% | 5.7ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:774` |
| 0.1% | 26.6ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2439` |
| 0.1% | 26.3ms | 0.0% | 0us | `(module)` | `/tmp/ptb6prof/bench-advance.ts:6` |
| 0.1% | 26.2ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10953` |
| 0.1% | 26.2ms | 0.1% | 26.2ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts` |
| 0.1% | 26.0ms | 0.0% | 1.2ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:499` |
| 0.1% | 25.8ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:202` |
| 0.1% | 25.8ms | 0.1% | 25.8ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2360` |
| 0.1% | 25.7ms | 0.1% | 21.3ms | `sort` | `[native code]` |
| 0.1% | 25.7ms | 0.0% | 4.9ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4210` |
| 0.1% | 25.7ms | 0.0% | 0us | `shape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4946` |
| 0.1% | 25.6ms | 0.0% | 1.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2571` |
| 0.1% | 25.5ms | 0.0% | 1.0ms | `incomingPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:366` |
| 0.1% | 25.3ms | 0.0% | 3.6ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:974` |
| 0.1% | 25.1ms | 0.0% | 1.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1554` |
| 0.1% | 24.8ms | 0.1% | 24.8ms | `cloneObject` | `[native code]` |
| 0.1% | 24.7ms | 0.0% | 963us | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4191` |
| 0.1% | 24.7ms | 0.1% | 24.7ms | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:530` |
| 0.1% | 24.6ms | 0.1% | 20.6ms | `shellCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:8` |
| 0.1% | 24.5ms | 0.0% | 1.0ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3948` |
| 0.1% | 24.3ms | 0.0% | 3.0ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4868` |
| 0.1% | 24.3ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2694` |
| 0.1% | 24.1ms | 0.1% | 24.1ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:311` |
| 0.1% | 24.1ms | 0.0% | 5.2ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3917` |
| 0.1% | 24.1ms | 0.1% | 24.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11912` |
| 0.1% | 24.1ms | 0.0% | 8.8ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1458` |
| 0.1% | 24.0ms | 0.0% | 11.8ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2290` |
| 0.1% | 24.0ms | 0.0% | 917us | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4194` |
| 0.1% | 23.8ms | 0.0% | 3.1ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4572` |
| 0.1% | 23.7ms | 0.0% | 1.1ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:495` |
| 0.1% | 23.6ms | 0.0% | 6.0ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:303` |
| 0.1% | 22.6ms | 0.1% | 22.6ms | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2016` |
| 0.1% | 22.6ms | 0.1% | 22.6ms | `gridScale` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:119` |
| 0.1% | 22.6ms | 0.0% | 5.5ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:518` |
| 0.1% | 22.5ms | 0.0% | 957us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2402` |
| 0.1% | 22.5ms | 0.0% | 5.5ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:98` |
| 0.1% | 22.4ms | 0.0% | 8.2ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:167` |
| 0.1% | 22.1ms | 0.0% | 6.5ms | `isReply` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1870` |
| 0.1% | 22.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10647` |
| 0.1% | 21.9ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2897` |
| 0.1% | 21.6ms | 0.0% | 4.2ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4876` |
| 0.1% | 21.5ms | 0.0% | 19.4ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:517` |
| 0.1% | 21.4ms | 0.1% | 21.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11992` |
| 0.1% | 21.3ms | 0.1% | 21.3ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 0.1% | 21.3ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10597` |
| 0.1% | 21.1ms | 0.0% | 4.8ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2694` |
| 0.1% | 21.0ms | 0.1% | 21.0ms | `chunked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:44` |
| 0.1% | 20.9ms | 0.1% | 20.9ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:177` |
| 0.1% | 20.3ms | 0.0% | 0us | `showsTimestamp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts:33` |
| 0.1% | 20.2ms | 0.1% | 20.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:499` |
| 0.1% | 20.2ms | 0.0% | 12.3ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4885` |
| 0.1% | 20.2ms | 0.0% | 0us | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:850` |
| 0.1% | 20.1ms | 0.0% | 19.0ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3957` |
| 0.1% | 20.0ms | 0.1% | 20.0ms | `pullRequestRowKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.1% | 20.0ms | 0.0% | 2.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11021` |
| 0.1% | 19.9ms | 0.0% | 0us | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:309` |
| 0.1% | 19.9ms | 0.0% | 18.9ms | `putOrder` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:48` |
| 0.1% | 19.9ms | 0.0% | 18.7ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4294` |
| 0.0% | 19.7ms | 0.0% | 1.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2574` |
| 0.0% | 19.6ms | 0.0% | 19.6ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 19.6ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2571` |
| 0.0% | 19.5ms | 0.0% | 0us | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9887` |
| 0.0% | 19.3ms | 0.0% | 19.3ms | `turnHeaderId` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4170` |
| 0.0% | 19.3ms | 0.0% | 3.3ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:96` |
| 0.0% | 19.3ms | 0.0% | 922us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2481` |
| 0.0% | 19.2ms | 0.0% | 6.2ms | `drawsNothing` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2871` |
| 0.0% | 19.2ms | 0.0% | 1.0ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:187` |
| 0.0% | 19.1ms | 0.0% | 19.1ms | `noteNotRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:128` |
| 0.0% | 19.0ms | 0.0% | 19.0ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1645` |
| 0.0% | 19.0ms | 0.0% | 16.9ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12007` |
| 0.0% | 19.0ms | 0.0% | 0us | `say` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:320` |
| 0.0% | 19.0ms | 0.0% | 1.1ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4218` |
| 0.0% | 18.8ms | 0.0% | 14.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11989` |
| 0.0% | 18.8ms | 0.0% | 14.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11955` |
| 0.0% | 18.8ms | 0.0% | 0us | `emit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11612` |
| 0.0% | 18.8ms | 0.0% | 18.8ms | `pageShown` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:18140` |
| 0.0% | 18.8ms | 0.0% | 16.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11965` |
| 0.0% | 18.7ms | 0.0% | 18.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 18.7ms | 0.0% | 18.7ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:48` |
| 0.0% | 18.6ms | 0.0% | 6.8ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:801` |
| 0.0% | 18.6ms | 0.0% | 2.2ms | `runIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:127` |
| 0.0% | 18.5ms | 0.0% | 18.5ms | `namedIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:879` |
| 0.0% | 18.5ms | 0.0% | 3.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12002` |
| 0.0% | 18.4ms | 0.0% | 4.4ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4322` |
| 0.0% | 18.2ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2781` |
| 0.0% | 18.2ms | 0.0% | 0us | `renderRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3359` |
| 0.0% | 18.2ms | 0.0% | 10.7ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:504` |
| 0.0% | 18.2ms | 0.0% | 18.2ms | `stringify` | `[native code]` |
| 0.0% | 18.2ms | 0.0% | 17.2ms | `replyFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:316` |
| 0.0% | 18.1ms | 0.0% | 10.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:948` |
| 0.0% | 17.8ms | 0.0% | 11.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11922` |
| 0.0% | 17.7ms | 0.0% | 0us | `isFinalAnswer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1871` |
| 0.0% | 17.6ms | 0.0% | 17.6ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:257` |
| 0.0% | 17.6ms | 0.0% | 17.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9917` |
| 0.0% | 17.4ms | 0.0% | 0us | `think` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:283` |
| 0.0% | 17.4ms | 0.0% | 0us | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:849` |
| 0.0% | 17.3ms | 0.0% | 0us | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3963` |
| 0.0% | 17.2ms | 0.0% | 5.7ms | `continuationStart` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4243` |
| 0.0% | 17.2ms | 0.0% | 13.7ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:132` |
| 0.0% | 17.2ms | 0.0% | 15.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11945` |
| 0.0% | 17.1ms | 0.0% | 0us | `shows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4861` |
| 0.0% | 17.1ms | 0.0% | 17.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4315` |
| 0.0% | 17.1ms | 0.0% | 17.1ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9884` |
| 0.0% | 17.1ms | 0.0% | 6.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:986` |
| 0.0% | 17.0ms | 0.0% | 17.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:955` |
| 0.0% | 17.0ms | 0.0% | 17.0ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:334` |
| 0.0% | 16.9ms | 0.0% | 16.9ms | `storedOverrides` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:76` |
| 0.0% | 16.9ms | 0.0% | 0us | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4866` |
| 0.0% | 16.9ms | 0.0% | 3.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1406` |
| 0.0% | 16.7ms | 0.0% | 0us | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4406` |
| 0.0% | 16.5ms | 0.0% | 0us | `landSteer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11425` |
| 0.0% | 16.4ms | 0.0% | 3.3ms | `out` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2565` |
| 0.0% | 16.4ms | 0.0% | 16.4ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 16.3ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2637` |
| 0.0% | 16.3ms | 0.0% | 16.3ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1644` |
| 0.0% | 16.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10471` |
| 0.0% | 16.2ms | 0.0% | 1.2ms | `livesUnderHeader` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4165` |
| 0.0% | 16.2ms | 0.0% | 3.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:938` |
| 0.0% | 16.2ms | 0.0% | 0us | `firstDateUnchanged` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:597` |
| 0.0% | 16.2ms | 0.0% | 4.9ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:145` |
| 0.0% | 16.0ms | 0.0% | 16.0ms | `rowMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:230` |
| 0.0% | 16.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9909` |
| 0.0% | 15.8ms | 0.0% | 1.2ms | `endAssistantSegment` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11599` |
| 0.0% | 15.7ms | 0.0% | 3.3ms | `answeringPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1357` |
| 0.0% | 15.7ms | 0.0% | 15.7ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:414` |
| 0.0% | 15.7ms | 0.0% | 11.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4435` |
| 0.0% | 15.6ms | 0.0% | 10.2ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:31` |
| 0.0% | 15.6ms | 0.0% | 15.6ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 15.6ms | 0.0% | 15.6ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:42` |
| 0.0% | 15.5ms | 0.0% | 10.0ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4569` |
| 0.0% | 15.5ms | 0.0% | 15.5ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:299` |
| 0.0% | 15.5ms | 0.0% | 8.9ms | `wallSpan` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:166` |
| 0.0% | 15.4ms | 0.0% | 1.2ms | `appendThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:317` |
| 0.0% | 15.3ms | 0.0% | 15.3ms | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:31` |
| 0.0% | 15.2ms | 0.0% | 968us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2309` |
| 0.0% | 15.1ms | 0.0% | 2.3ms | `shownAgentNames` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1997` |
| 0.0% | 15.1ms | 0.0% | 14.2ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1610` |
| 0.0% | 15.1ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2704` |
| 0.0% | 15.1ms | 0.0% | 888us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3361` |
| 0.0% | 15.1ms | 0.0% | 0us | `nextDrawnRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2874` |
| 0.0% | 15.0ms | 0.0% | 15.0ms | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` |
| 0.0% | 14.9ms | 0.0% | 14.9ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:363` |
| 0.0% | 14.8ms | 0.0% | 6.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11872` |
| 0.0% | 14.8ms | 0.0% | 14.8ms | `settingArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/hostSettings.ts:62` |
| 0.0% | 14.8ms | 0.0% | 5.1ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:320` |
| 0.0% | 14.8ms | 0.0% | 0us | `unsentTaken` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:13259` |
| 0.0% | 14.7ms | 0.0% | 6.4ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1457` |
| 0.0% | 14.7ms | 0.0% | 0us | `say` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:321` |
| 0.0% | 14.4ms | 0.0% | 1.1ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4300` |
| 0.0% | 14.4ms | 0.0% | 3.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:869` |
| 0.0% | 14.3ms | 0.0% | 10.1ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:187` |
| 0.0% | 14.2ms | 0.0% | 14.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10992` |
| 0.0% | 14.1ms | 0.0% | 2.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11029` |
| 0.0% | 13.9ms | 0.0% | 1.2ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3788` |
| 0.0% | 13.6ms | 0.0% | 3.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11915` |
| 0.0% | 13.6ms | 0.0% | 13.6ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11947` |
| 0.0% | 13.6ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10677` |
| 0.0% | 13.5ms | 0.0% | 13.5ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:343` |
| 0.0% | 13.4ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11910` |
| 0.0% | 13.4ms | 0.0% | 13.4ms | `markAgentProgressSource` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:106` |
| 0.0% | 13.4ms | 0.0% | 11.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2606` |
| 0.0% | 13.4ms | 0.0% | 11.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11966` |
| 0.0% | 13.4ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4203` |
| 0.0% | 13.3ms | 0.0% | 12.3ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:46` |
| 0.0% | 13.3ms | 0.0% | 13.3ms | `headsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1935` |
| 0.0% | 13.3ms | 0.0% | 8.8ms | `withoutDrafts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3580` |
| 0.0% | 13.2ms | 0.0% | 1.2ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4578` |
| 0.0% | 13.2ms | 0.0% | 0us | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11172` |
| 0.0% | 13.2ms | 0.0% | 13.2ms | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3480` |
| 0.0% | 13.2ms | 0.0% | 13.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3641` |
| 0.0% | 13.2ms | 0.0% | 0us | `offersShown` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/offer/offersShown.ts:19` |
| 0.0% | 13.2ms | 0.0% | 13.2ms | `liveLineFrame` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:123` |
| 0.0% | 13.1ms | 0.0% | 11.9ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:517` |
| 0.0% | 13.1ms | 0.0% | 13.1ms | `publishRowSeq` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:104` |
| 0.0% | 13.1ms | 0.0% | 0us | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:915` |
| 0.0% | 13.1ms | 0.0% | 12.0ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:144` |
| 0.0% | 13.1ms | 0.0% | 13.1ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:52` |
| 0.0% | 12.9ms | 0.0% | 12.9ms | `withTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:67` |
| 0.0% | 12.8ms | 0.0% | 8.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11977` |
| 0.0% | 12.8ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:795` |
| 0.0% | 12.8ms | 0.0% | 7.5ms | `retryTargetAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:351` |
| 0.0% | 12.7ms | 0.0% | 10.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11928` |
| 0.0% | 12.6ms | 0.0% | 1.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:998` |
| 0.0% | 12.5ms | 0.0% | 12.5ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 12.4ms | 0.0% | 968us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:322` |
| 0.0% | 12.4ms | 0.0% | 12.4ms | `withTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts` |
| 0.0% | 12.4ms | 0.0% | 12.4ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:165` |
| 0.0% | 12.4ms | 0.0% | 3.5ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:515` |
| 0.0% | 12.3ms | 0.0% | 1.1ms | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4624` |
| 0.0% | 12.3ms | 0.0% | 0us | `earlierRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4831` |
| 0.0% | 12.2ms | 0.0% | 12.2ms | `matchAll` | `[native code]` |
| 0.0% | 12.2ms | 0.0% | 10.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11976` |
| 0.0% | 12.2ms | 0.0% | 12.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11183` |
| 0.0% | 12.1ms | 0.0% | 12.1ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4325` |
| 0.0% | 12.1ms | 0.0% | 12.1ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3900` |
| 0.0% | 12.0ms | 0.0% | 12.0ms | `(module)` | `/tmp/ptb6prof/bench-advance.ts:14` |
| 0.0% | 11.9ms | 0.0% | 10.7ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:210` |
| 0.0% | 11.9ms | 0.0% | 0us | `foldSegments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1967` |
| 0.0% | 11.9ms | 0.0% | 11.9ms | `withSubagentLines` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:441` |
| 0.0% | 11.9ms | 0.0% | 8.6ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12021` |
| 0.0% | 11.9ms | 0.0% | 1.0ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:513` |
| 0.0% | 11.7ms | 0.0% | 2.1ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4570` |
| 0.0% | 11.7ms | 0.0% | 3.6ms | `ownSteerIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4015` |
| 0.0% | 11.6ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11927` |
| 0.0% | 11.6ms | 0.0% | 0us | `publishedSubagentViews` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:15979` |
| 0.0% | 11.5ms | 0.0% | 2.2ms | `transcriptLineRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:45` |
| 0.0% | 11.5ms | 0.0% | 0us | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4193` |
| 0.0% | 11.5ms | 0.0% | 11.5ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:309` |
| 0.0% | 11.5ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:768` |
| 0.0% | 11.5ms | 0.0% | 11.5ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts` |
| 0.0% | 11.4ms | 0.0% | 0us | `pauseAssistantSegment` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11570` |
| 0.0% | 11.3ms | 0.0% | 8.1ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:387` |
| 0.0% | 11.2ms | 0.0% | 0us | `turnArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1377` |
| 0.0% | 11.1ms | 0.0% | 11.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1544` |
| 0.0% | 11.1ms | 0.0% | 2.0ms | `foldsInOrder` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5197` |
| 0.0% | 11.1ms | 0.0% | 0us | `shownQueue` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:13920` |
| 0.0% | 11.1ms | 0.0% | 1.2ms | `visit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:29` |
| 0.0% | 11.1ms | 0.0% | 11.1ms | `backgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 11.0ms | 0.0% | 4.6ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11975` |
| 0.0% | 11.0ms | 0.0% | 920us | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4203` |
| 0.0% | 11.0ms | 0.0% | 11.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:601` |
| 0.0% | 11.0ms | 0.0% | 11.0ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:300` |
| 0.0% | 11.0ms | 0.0% | 10.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:975` |
| 0.0% | 10.9ms | 0.0% | 10.9ms | `includes` | `[native code]` |
| 0.0% | 10.9ms | 0.0% | 8.9ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11943` |
| 0.0% | 10.9ms | 0.0% | 3.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2403` |
| 0.0% | 10.9ms | 0.0% | 5.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11950` |
| 0.0% | 10.8ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1443` |
| 0.0% | 10.8ms | 0.0% | 8.6ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11997` |
| 0.0% | 10.8ms | 0.0% | 0us | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4438` |
| 0.0% | 10.8ms | 0.0% | 0us | `tool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:494` |
| 0.0% | 10.5ms | 0.0% | 7.6ms | `renderCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/renderCall.ts:45` |
| 0.0% | 10.5ms | 0.0% | 1.0ms | `withoutReadWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3749` |
| 0.0% | 10.5ms | 0.0% | 0us | `think` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4560` |
| 0.0% | 10.4ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2488` |
| 0.0% | 10.4ms | 0.0% | 6.9ms | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:140` |
| 0.0% | 10.4ms | 0.0% | 10.4ms | `textFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 10.3ms | 0.0% | 8.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10894` |
| 0.0% | 10.2ms | 0.0% | 10.2ms | `seekReplay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 10.1ms | 0.0% | 7.7ms | `isWorkNarration` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5008` |
| 0.0% | 10.0ms | 0.0% | 7.7ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:867` |
| 0.0% | 9.9ms | 0.0% | 1.1ms | `appendLaneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:596` |
| 0.0% | 9.9ms | 0.0% | 8.7ms | `hasMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:6` |
| 0.0% | 9.8ms | 0.0% | 3.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:727` |
| 0.0% | 9.8ms | 0.0% | 9.8ms | `sameIds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:483` |
| 0.0% | 9.8ms | 0.0% | 1.3ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3796` |
| 0.0% | 9.8ms | 0.0% | 5.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12004` |
| 0.0% | 9.8ms | 0.0% | 0us | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1900` |
| 0.0% | 9.7ms | 0.0% | 3.1ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:208` |
| 0.0% | 9.7ms | 0.0% | 4.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2767` |
| 0.0% | 9.7ms | 0.0% | 9.7ms | `get` | `[native code]` |
| 0.0% | 9.7ms | 0.0% | 9.7ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10984` |
| 0.0% | 9.7ms | 0.0% | 9.7ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:634` |
| 0.0% | 9.7ms | 0.0% | 9.7ms | `lineCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 9.6ms | 0.0% | 6.5ms | `appendThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:318` |
| 0.0% | 9.4ms | 0.0% | 0us | `withoutWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:171` |
| 0.0% | 9.3ms | 0.0% | 9.3ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4203` |
| 0.0% | 9.3ms | 0.0% | 2.4ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2472` |
| 0.0% | 9.3ms | 0.0% | 5.5ms | `prevDrawnRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2889` |
| 0.0% | 9.3ms | 0.0% | 9.3ms | `rowAirLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:37` |
| 0.0% | 9.3ms | 0.0% | 9.3ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:120` |
| 0.0% | 9.2ms | 0.0% | 8.0ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:205` |
| 0.0% | 9.1ms | 0.0% | 3.4ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2362` |
| 0.0% | 9.0ms | 0.0% | 6.6ms | `withRetry` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3716` |
| 0.0% | 9.0ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10993` |
| 0.0% | 9.0ms | 0.0% | 9.0ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:30` |
| 0.0% | 9.0ms | 0.0% | 9.0ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 9.0ms | 0.0% | 0us | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:242` |
| 0.0% | 8.9ms | 0.0% | 5.5ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2519` |
| 0.0% | 8.9ms | 0.0% | 1.8ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10765` |
| 0.0% | 8.9ms | 0.0% | 8.9ms | `WeakRef` | `[native code]` |
| 0.0% | 8.9ms | 0.0% | 0us | `isWorkNarration` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5013` |
| 0.0% | 8.8ms | 0.0% | 8.8ms | `add` | `[native code]` |
| 0.0% | 8.8ms | 0.0% | 5.7ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:877` |
| 0.0% | 8.8ms | 0.0% | 8.8ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:499` |
| 0.0% | 8.8ms | 0.0% | 7.7ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1404` |
| 0.0% | 8.7ms | 0.0% | 8.7ms | `finish` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:45` |
| 0.0% | 8.7ms | 0.0% | 8.7ms | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 8.7ms | 0.0% | 2.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2992` |
| 0.0% | 8.7ms | 0.0% | 8.7ms | `get` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts` |
| 0.0% | 8.6ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3362` |
| 0.0% | 8.6ms | 0.0% | 8.6ms | `staysOut` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 8.6ms | 0.0% | 0us | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:243` |
| 0.0% | 8.6ms | 0.0% | 1.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4242` |
| 0.0% | 8.6ms | 0.0% | 8.6ms | `/(?<![\w/.:#-])([\w-][\w.-]*)\/([\w.-]+)#(\d+)\b/g` | `[native code]` |
| 0.0% | 8.6ms | 0.0% | 8.6ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3351` |
| 0.0% | 8.5ms | 0.0% | 2.1ms | `headsOwnTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4459` |
| 0.0% | 8.5ms | 0.0% | 8.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11887` |
| 0.0% | 8.5ms | 0.0% | 8.5ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:32` |
| 0.0% | 8.5ms | 0.0% | 7.5ms | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:129` |
| 0.0% | 8.5ms | 0.0% | 8.5ms | `clearTimeout` | `[native code]` |
| 0.0% | 8.5ms | 0.0% | 1.2ms | `repliesIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2070` |
| 0.0% | 8.5ms | 0.0% | 8.5ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1536` |
| 0.0% | 8.5ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9925` |
| 0.0% | 8.5ms | 0.0% | 4.1ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:502` |
| 0.0% | 8.4ms | 0.0% | 0us | `member` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:65` |
| 0.0% | 8.4ms | 0.0% | 4.1ms | `gridLength` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:5` |
| 0.0% | 8.3ms | 0.0% | 5.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10879` |
| 0.0% | 8.3ms | 0.0% | 8.3ms | `push` | `[native code]` |
| 0.0% | 8.3ms | 0.0% | 0us | `rowEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2948` |
| 0.0% | 8.3ms | 0.0% | 0us | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:132` |
| 0.0% | 8.2ms | 0.0% | 8.2ms | `LINE` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 8.2ms | 0.0% | 1.1ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4577` |
| 0.0% | 8.1ms | 0.0% | 8.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9901` |
| 0.0% | 8.1ms | 0.0% | 5.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:871` |
| 0.0% | 8.1ms | 0.0% | 1.2ms | `mcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:43` |
| 0.0% | 8.0ms | 0.0% | 8.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:603` |
| 0.0% | 8.0ms | 0.0% | 0us | `foldSegments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1958` |
| 0.0% | 8.0ms | 0.0% | 4.5ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2494` |
| 0.0% | 8.0ms | 0.0% | 8.0ms | `statusEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2801` |
| 0.0% | 7.9ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10739` |
| 0.0% | 7.9ms | 0.0% | 0us | `think` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4562` |
| 0.0% | 7.9ms | 0.0% | 7.9ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1619` |
| 0.0% | 7.9ms | 0.0% | 3.1ms | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:135` |
| 0.0% | 7.8ms | 0.0% | 2.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10288` |
| 0.0% | 7.8ms | 0.0% | 5.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12020` |
| 0.0% | 7.8ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1488` |
| 0.0% | 7.8ms | 0.0% | 3.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11941` |
| 0.0% | 7.7ms | 0.0% | 7.7ms | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:127` |
| 0.0% | 7.7ms | 0.0% | 7.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11973` |
| 0.0% | 7.7ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10721` |
| 0.0% | 7.7ms | 0.0% | 7.7ms | `liveGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:75` |
| 0.0% | 7.7ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10433` |
| 0.0% | 7.6ms | 0.0% | 7.6ms | `markPullRequestActivityVersion` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:434` |
| 0.0% | 7.6ms | 0.0% | 0us | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:929` |
| 0.0% | 7.6ms | 0.0% | 3.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11990` |
| 0.0% | 7.6ms | 0.0% | 2.3ms | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1903` |
| 0.0% | 7.6ms | 0.0% | 7.6ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:5` |
| 0.0% | 7.6ms | 0.0% | 5.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4322` |
| 0.0% | 7.5ms | 0.0% | 6.5ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10989` |
| 0.0% | 7.5ms | 0.0% | 3.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11969` |
| 0.0% | 7.4ms | 0.0% | 2.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10714` |
| 0.0% | 7.4ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10347` |
| 0.0% | 7.4ms | 0.0% | 5.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11954` |
| 0.0% | 7.4ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2663` |
| 0.0% | 7.4ms | 0.0% | 7.4ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:95` |
| 0.0% | 7.3ms | 0.0% | 5.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12003` |
| 0.0% | 7.3ms | 0.0% | 7.3ms | `clear` | `[native code]` |
| 0.0% | 7.3ms | 0.0% | 7.3ms | `(module)` | `/tmp/ptb6prof/bench-advance.ts:12` |
| 0.0% | 7.3ms | 0.0% | 3.0ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:254` |
| 0.0% | 7.2ms | 0.0% | 1.2ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:352` |
| 0.0% | 7.2ms | 0.0% | 1.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2930` |
| 0.0% | 7.2ms | 0.0% | 0us | `toolEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:503` |
| 0.0% | 7.2ms | 0.0% | 7.2ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:40` |
| 0.0% | 7.2ms | 0.0% | 970us | `workedHeadGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:265` |
| 0.0% | 7.2ms | 0.0% | 3.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9926` |
| 0.0% | 7.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10665` |
| 0.0% | 7.1ms | 0.0% | 6.1ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:149` |
| 0.0% | 7.1ms | 0.0% | 7.1ms | `publish` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowUpdates.ts:22` |
| 0.0% | 7.1ms | 0.0% | 0us | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:928` |
| 0.0% | 7.1ms | 0.0% | 6.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10944` |
| 0.0% | 7.0ms | 0.0% | 7.0ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1166` |
| 0.0% | 7.0ms | 0.0% | 7.0ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:909` |
| 0.0% | 7.0ms | 0.0% | 0us | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3923` |
| 0.0% | 7.0ms | 0.0% | 0us | `tool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:478` |
| 0.0% | 7.0ms | 0.0% | 7.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2270` |
| 0.0% | 6.9ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2693` |
| 0.0% | 6.9ms | 0.0% | 6.9ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts` |
| 0.0% | 6.9ms | 0.0% | 1.2ms | `unwrap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:156` |
| 0.0% | 6.8ms | 0.0% | 3.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11981` |
| 0.0% | 6.8ms | 0.0% | 6.8ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4938` |
| 0.0% | 6.8ms | 0.0% | 6.8ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:508` |
| 0.0% | 6.8ms | 0.0% | 5.5ms | `withSender` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:401` |
| 0.0% | 6.8ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1540` |
| 0.0% | 6.7ms | 0.0% | 6.7ms | `isAnswer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1781` |
| 0.0% | 6.7ms | 0.0% | 6.7ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:201` |
| 0.0% | 6.7ms | 0.0% | 6.7ms | `foldSegments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1947` |
| 0.0% | 6.7ms | 0.0% | 2.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5018` |
| 0.0% | 6.6ms | 0.0% | 0us | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4873` |
| 0.0% | 6.6ms | 0.0% | 1.1ms | `tailGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:392` |
| 0.0% | 6.6ms | 0.0% | 2.4ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2830` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:319` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `(unknown)` | `[native code]` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4404` |
| 0.0% | 6.6ms | 0.0% | 3.6ms | `steps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4908` |
| 0.0% | 6.6ms | 0.0% | 3.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4434` |
| 0.0% | 6.6ms | 0.0% | 5.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10712` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4423` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `toolDiffs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:22` |
| 0.0% | 6.5ms | 0.0% | 4.5ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4319` |
| 0.0% | 6.5ms | 0.0% | 3.2ms | `noticeUnderFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1956` |
| 0.0% | 6.5ms | 0.0% | 5.6ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:689` |
| 0.0% | 6.5ms | 0.0% | 6.5ms | `MessagePlacement` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts` |
| 0.0% | 6.5ms | 0.0% | 5.2ms | `exec` | `[native code]` |
| 0.0% | 6.5ms | 0.0% | 6.5ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10943` |
| 0.0% | 6.5ms | 0.0% | 916us | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3968` |
| 0.0% | 6.5ms | 0.0% | 6.5ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10060` |
| 0.0% | 6.4ms | 0.0% | 6.4ms | `Map` | `[native code]` |
| 0.0% | 6.4ms | 0.0% | 4.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12006` |
| 0.0% | 6.4ms | 0.0% | 6.4ms | `isQuietThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts:28` |
| 0.0% | 6.4ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10942` |
| 0.0% | 6.3ms | 0.0% | 3.0ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:301` |
| 0.0% | 6.3ms | 0.0% | 0us | `repliesIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2066` |
| 0.0% | 6.3ms | 0.0% | 4.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11988` |
| 0.0% | 6.3ms | 0.0% | 6.3ms | `compactPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4454` |
| 0.0% | 6.3ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10348` |
| 0.0% | 6.2ms | 0.0% | 6.2ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4935` |
| 0.0% | 6.2ms | 0.0% | 6.2ms | `workedHeadGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:261` |
| 0.0% | 6.2ms | 0.0% | 0us | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:345` |
| 0.0% | 6.2ms | 0.0% | 6.2ms | `delete` | `[native code]` |
| 0.0% | 6.2ms | 0.0% | 1.1ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4376` |
| 0.0% | 6.2ms | 0.0% | 6.2ms | `liveWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 6.2ms | 0.0% | 6.2ms | `noteChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:469` |
| 0.0% | 6.2ms | 0.0% | 966us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2549` |
| 0.0% | 6.1ms | 0.0% | 927us | `incomingPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:352` |
| 0.0% | 6.1ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1406` |
| 0.0% | 6.0ms | 0.0% | 1.9ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11946` |
| 0.0% | 6.0ms | 0.0% | 6.0ms | `ownsSlot` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:384` |
| 0.0% | 5.9ms | 0.0% | 5.9ms | `rowMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:242` |
| 0.0% | 5.9ms | 0.0% | 5.9ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:510` |
| 0.0% | 5.9ms | 0.0% | 5.9ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1011` |
| 0.0% | 5.9ms | 0.0% | 5.9ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:360` |
| 0.0% | 5.9ms | 0.0% | 2.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10059` |
| 0.0% | 5.9ms | 0.0% | 5.9ms | `isFailed` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:222` |
| 0.0% | 5.9ms | 0.0% | 5.9ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4346` |
| 0.0% | 5.8ms | 0.0% | 5.8ms | `landSteer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11424` |
| 0.0% | 5.8ms | 0.0% | 5.8ms | `readMember` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:71` |
| 0.0% | 5.8ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2496` |
| 0.0% | 5.8ms | 0.0% | 5.8ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:609` |
| 0.0% | 5.7ms | 0.0% | 5.7ms | `turnTotals` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11252` |
| 0.0% | 5.7ms | 0.0% | 5.7ms | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:25` |
| 0.0% | 5.7ms | 0.0% | 934us | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:348` |
| 0.0% | 5.7ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2891` |
| 0.0% | 5.7ms | 0.0% | 0us | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:930` |
| 0.0% | 5.7ms | 0.0% | 5.7ms | `markPullRequestCommandVersion` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:437` |
| 0.0% | 5.7ms | 0.0% | 5.7ms | `drawnTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3650` |
| 0.0% | 5.7ms | 0.0% | 5.7ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2925` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10876` |
| 0.0% | 5.6ms | 0.0% | 0us | `latestRunSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4922` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11023` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `base` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:133` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `isSubagentGroup` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentRows.ts:107` |
| 0.0% | 5.6ms | 0.0% | 4.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9919` |
| 0.0% | 5.5ms | 0.0% | 3.3ms | `textFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:288` |
| 0.0% | 5.5ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10729` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `serialOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:17` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:116` |
| 0.0% | 5.5ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1534` |
| 0.0% | 5.5ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10941` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `max` | `[native code]` |
| 0.0% | 5.5ms | 0.0% | 1.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:963` |
| 0.0% | 5.5ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11911` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `spanTimes` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:83` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:42` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11995` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `isOwnTurnLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1947` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11021` |
| 0.0% | 5.4ms | 0.0% | 4.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10982` |
| 0.0% | 5.4ms | 0.0% | 0us | `showsTimestamp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts:31` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `runningCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10874` |
| 0.0% | 5.4ms | 0.0% | 3.3ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:201` |
| 0.0% | 5.3ms | 0.0% | 5.3ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1975` |
| 0.0% | 5.3ms | 0.0% | 5.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2720` |
| 0.0% | 5.3ms | 0.0% | 0us | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:557` |
| 0.0% | 5.3ms | 0.0% | 5.3ms | `promptRecorded` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/handedBack.ts:28` |
| 0.0% | 5.3ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2398` |
| 0.0% | 5.3ms | 0.0% | 5.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2397` |
| 0.0% | 5.3ms | 0.0% | 5.3ms | `withSubagentLines` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:443` |
| 0.0% | 5.3ms | 0.0% | 5.3ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:267` |
| 0.0% | 5.3ms | 0.0% | 3.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9950` |
| 0.0% | 5.2ms | 0.0% | 5.2ms | `turnTotals` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11274` |
| 0.0% | 5.2ms | 0.0% | 5.2ms | `isRetryablePrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 5.2ms | 0.0% | 0us | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:380` |
| 0.0% | 5.2ms | 0.0% | 0us | `liveStepGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:91` |
| 0.0% | 5.2ms | 0.0% | 5.2ms | `noticeOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:66` |
| 0.0% | 5.2ms | 0.0% | 5.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:132` |
| 0.0% | 5.1ms | 0.0% | 5.1ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:139` |
| 0.0% | 5.1ms | 0.0% | 0us | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:39` |
| 0.0% | 5.1ms | 0.0% | 5.1ms | `latestRunSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 5.1ms | 0.0% | 4.2ms | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:424` |
| 0.0% | 5.1ms | 0.0% | 926us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10889` |
| 0.0% | 5.1ms | 0.0% | 5.1ms | `pullRequestRowKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:453` |
| 0.0% | 5.1ms | 0.0% | 5.1ms | `unwrap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:231` |
| 0.0% | 5.0ms | 0.0% | 5.0ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:128` |
| 0.0% | 5.0ms | 0.0% | 4.0ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:514` |
| 0.0% | 5.0ms | 0.0% | 5.0ms | `foregroundAgents` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 5.0ms | 0.0% | 5.0ms | `promptRecorded` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/handedBack.ts:30` |
| 0.0% | 5.0ms | 0.0% | 5.0ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:208` |
| 0.0% | 4.8ms | 0.0% | 4.8ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10974` |
| 0.0% | 4.8ms | 0.0% | 4.8ms | `lateSteersLast` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 4.8ms | 0.0% | 4.8ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:184` |
| 0.0% | 4.8ms | 0.0% | 4.8ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4567` |
| 0.0% | 4.8ms | 0.0% | 4.8ms | `hiddenInBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts:202` |
| 0.0% | 4.8ms | 0.0% | 4.8ms | `footerWorkingGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:308` |
| 0.0% | 4.8ms | 0.0% | 4.8ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 4.8ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11043` |
| 0.0% | 4.7ms | 0.0% | 2.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:728` |
| 0.0% | 4.7ms | 0.0% | 2.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:260` |
| 0.0% | 4.7ms | 0.0% | 0us | `out` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2570` |
| 0.0% | 4.7ms | 0.0% | 2.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:788` |
| 0.0% | 4.7ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10772` |
| 0.0% | 4.7ms | 0.0% | 2.2ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:211` |
| 0.0% | 4.7ms | 0.0% | 0us | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:616` |
| 0.0% | 4.7ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:647` |
| 0.0% | 4.6ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2722` |
| 0.0% | 4.6ms | 0.0% | 3.6ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4430` |
| 0.0% | 4.6ms | 0.0% | 3.5ms | `performIteration` | `[native code]` |
| 0.0% | 4.6ms | 0.0% | 3.3ms | `visibleToolItems` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:23` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `spanTimes` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:84` |
| 0.0% | 4.6ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10700` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 4.6ms | 0.0% | 3.6ms | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4997` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `views` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:891` |
| 0.0% | 4.6ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10477` |
| 0.0% | 4.6ms | 0.0% | 2.4ms | `promptRoot` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:18130` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:45` |
| 0.0% | 4.5ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:287` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:374` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:176` |
| 0.0% | 4.5ms | 0.0% | 1.2ms | `lineCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4678` |
| 0.0% | 4.5ms | 0.0% | 0us | `lineCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4694` |
| 0.0% | 4.5ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:619` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `isAgentPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2158` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `harnessIntoStretches` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2185` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:519` |
| 0.0% | 4.5ms | 0.0% | 0us | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:550` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `Symbol` | `[native code]` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12035` |
| 0.0% | 4.5ms | 0.0% | 3.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10969` |
| 0.0% | 4.5ms | 0.0% | 1.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11940` |
| 0.0% | 4.5ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10808` |
| 0.0% | 4.5ms | 0.0% | 0us | `replay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2214` |
| 0.0% | 4.5ms | 0.0% | 0us | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3789` |
| 0.0% | 4.5ms | 0.0% | 0us | `turnArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1379` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:770` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11154` |
| 0.0% | 4.4ms | 0.0% | 1.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2935` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4996` |
| 0.0% | 4.4ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9958` |
| 0.0% | 4.4ms | 0.0% | 2.2ms | `imagesFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:307` |
| 0.0% | 4.4ms | 0.0% | 927us | `sinceAboveWorked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1659` |
| 0.0% | 4.4ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9959` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:184` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `keepsOwnRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 4.4ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2919` |
| 0.0% | 4.4ms | 0.0% | 3.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:841` |
| 0.0% | 4.4ms | 0.0% | 3.2ms | `promptRecorded` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/handedBack.ts:27` |
| 0.0% | 4.4ms | 0.0% | 0us | `latestRunSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4916` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `/^(?:(?:let me\|i['\u2019]ll\|i will) (?:check\|read\|look\|inspect\|search\|run\|test\|review\|verify\|wait)\|(?:i['\u2019]m \|i am )?(?:checking\|reading\|looking\|inspecting\|searching\|running\|testing\|reviewing\|verifying\|waiting))\b/i` | `[native code]` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `backgroundFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3280` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1515` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10890` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12012` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `shape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4951` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:504` |
| 0.0% | 4.3ms | 0.0% | 3.3ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1113` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` |
| 0.0% | 4.3ms | 0.0% | 0us | `startsSession` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1415` |
| 0.0% | 4.3ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2719` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `shownQueue` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 4.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11088` |
| 0.0% | 4.2ms | 0.0% | 1.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11983` |
| 0.0% | 4.2ms | 0.0% | 3.1ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:29` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `turnFoldStyle` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts` |
| 0.0% | 4.2ms | 0.0% | 0us | `rowEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2949` |
| 0.0% | 4.2ms | 0.0% | 0us | `steeredLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4059` |
| 0.0% | 4.2ms | 0.0% | 1.1ms | `umbrellaSteers` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5202` |
| 0.0% | 4.2ms | 0.0% | 3.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9961` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `opensBackgroundTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2003` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `pullRequestRowKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:449` |
| 0.0% | 4.2ms | 0.0% | 0us | `footerEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2956` |
| 0.0% | 4.2ms | 0.0% | 0us | `turnArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1376` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 4.2ms | 0.0% | 1.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4256` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:531` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10682` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `shellCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:7` |
| 0.0% | 4.1ms | 0.0% | 0us | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:931` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `markTranscriptSummaryVersion` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:440` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `deref` | `[native code]` |
| 0.0% | 4.1ms | 0.0% | 0us | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:249` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9931` |
| 0.0% | 4.0ms | 0.0% | 4.0ms | `text` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:39` |
| 0.0% | 4.0ms | 0.0% | 0us | `isAgentPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2154` |
| 0.0% | 4.0ms | 0.0% | 0us | `isReceivedLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2148` |
| 0.0% | 4.0ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1528` |
| 0.0% | 4.0ms | 0.0% | 0us | `toolDiffs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:31` |
| 0.0% | 4.0ms | 0.0% | 4.0ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:332` |
| 0.0% | 4.0ms | 0.0% | 4.0ms | `/&&\|\\|\\|\|\$\(\|[;\n&\|()]\|(?:(?:\\[^\s]\|(?!\$\()[^\s;&\|()]))+/g` | `[native code]` |
| 0.0% | 3.9ms | 0.0% | 3.9ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:376` |
| 0.0% | 3.9ms | 0.0% | 3.9ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts` |
| 0.0% | 3.8ms | 0.0% | 3.8ms | `/(?:edit\|write\|patch\|replace\|notebookedit)/` | `[native code]` |
| 0.0% | 3.7ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2436` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:428` |
| 0.0% | 3.6ms | 0.0% | 1.3ms | `inputPath` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:62` |
| 0.0% | 3.6ms | 0.0% | 0us | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:165` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `views` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:145` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `chunked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:47` |
| 0.0% | 3.6ms | 0.0% | 2.4ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2867` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10993` |
| 0.0% | 3.5ms | 0.0% | 0us | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:846` |
| 0.0% | 3.5ms | 0.0% | 2.3ms | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:142` |
| 0.0% | 3.5ms | 0.0% | 2.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3009` |
| 0.0% | 3.5ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2665` |
| 0.0% | 3.5ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2613` |
| 0.0% | 3.5ms | 0.0% | 2.3ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1411` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `lastWalkthrough` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/walkthroughModel.ts:156` |
| 0.0% | 3.5ms | 0.0% | 0us | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:98` |
| 0.0% | 3.5ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2434` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1115` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:170` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3350` |
| 0.0% | 3.4ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:948` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `awaitsPermission` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/toolGroups.ts` |
| 0.0% | 3.4ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2887` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1105` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10434` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `repliesIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2067` |
| 0.0% | 3.4ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10509` |
| 0.0% | 3.4ms | 0.0% | 2.2ms | `pasteRanges` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/promptCollapse.ts:93` |
| 0.0% | 3.4ms | 0.0% | 2.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4328` |
| 0.0% | 3.4ms | 0.0% | 2.1ms | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:133` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `stopSeesTurnOpen` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9370` |
| 0.0% | 3.4ms | 0.0% | 2.1ms | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:20` |
| 0.0% | 3.4ms | 0.0% | 2.3ms | `lateSteersLast` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1823` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12024` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:9` |
| 0.0% | 3.4ms | 0.0% | 0us | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:857` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:165` |
| 0.0% | 3.3ms | 0.0% | 2.4ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2667` |
| 0.0% | 3.3ms | 0.0% | 1.0ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11161` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:255` |
| 0.0% | 3.3ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11956` |
| 0.0% | 3.3ms | 0.0% | 2.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2724` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4990` |
| 0.0% | 3.3ms | 0.0% | 0us | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2018` |
| 0.0% | 3.3ms | 0.0% | 1.0ms | `carryOpenCalls` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9577` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `replace` | `[native code]` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 3.3ms | 0.0% | 1.1ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11708` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `views` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:916` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `markAgent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/perf.ts` |
| 0.0% | 3.3ms | 0.0% | 0us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11761` |
| 0.0% | 3.3ms | 0.0% | 1.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12019` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `fromEntries` | `[native code]` |
| 0.0% | 3.3ms | 0.0% | 0us | `takeChangedProgress` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:90` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:466` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10866` |
| 0.0% | 3.3ms | 0.0% | 0us | `steerDialogueIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5066` |
| 0.0% | 3.3ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10355` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `noteReplace` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11779` |
| 0.0% | 3.3ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11908` |
| 0.0% | 3.3ms | 0.0% | 998us | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:305` |
| 0.0% | 3.3ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11884` |
| 0.0% | 3.3ms | 0.0% | 0us | `answerAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1799` |
| 0.0% | 3.2ms | 0.0% | 1.2ms | `answerAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1797` |
| 0.0% | 3.2ms | 0.0% | 0us | `withoutHatEnds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:157` |
| 0.0% | 3.2ms | 0.0% | 0us | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:166` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:505` |
| 0.0% | 3.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10476` |
| 0.0% | 3.2ms | 0.0% | 2.1ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3978` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1416` |
| 0.0% | 3.2ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4195` |
| 0.0% | 3.2ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10492` |
| 0.0% | 3.2ms | 0.0% | 986us | `sameUsageStats` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/usageStats.ts:86` |
| 0.0% | 3.2ms | 0.0% | 0us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11696` |
| 0.0% | 3.2ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1452` |
| 0.0% | 3.2ms | 0.0% | 0us | `foldBackgroundTurns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts:180` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:400` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2282` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `earlierRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `/^[A-Za-z_]\w*\+?=$/` | `[native code]` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:85` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `keepsReplyRoom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2738` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11924` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `setDelivery` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:13081` |
| 0.0% | 3.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10527` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1609` |
| 0.0% | 3.1ms | 0.0% | 926us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:21` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:833` |
| 0.0% | 3.1ms | 0.0% | 0us | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2022` |
| 0.0% | 3.1ms | 0.0% | 0us | `headsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1942` |
| 0.0% | 3.1ms | 0.0% | 0us | `onlyQuietThoughts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:3459` |
| 0.0% | 3.1ms | 0.0% | 1.0ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1556` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3016` |
| 0.0% | 3.1ms | 0.0% | 0us | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:856` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:115` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:377` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `think` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4564` |
| 0.0% | 3.1ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2901` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `bareWorked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `isContinuationFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2939` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2695` |
| 0.0% | 3.1ms | 0.0% | 942us | `isIncomingRunLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2867` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12008` |
| 0.0% | 3.1ms | 0.0% | 918us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1977` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4548` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10447` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `lastWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:153` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `carryOpenCalls` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9576` |
| 0.0% | 3.0ms | 0.0% | 1.0ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:199` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:621` |
| 0.0% | 3.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10480` |
| 0.0% | 3.0ms | 0.0% | 2.0ms | `cliHost` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:295` |
| 0.0% | 3.0ms | 0.0% | 0us | `livesUnderHeader` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4148` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10373` |
| 0.0% | 2.9ms | 0.0% | 2.9ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:197` |
| 0.0% | 2.9ms | 0.0% | 2.9ms | `shapedLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3641` |
| 0.0% | 2.9ms | 0.0% | 1.8ms | `readCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/renderCall.ts:52` |
| 0.0% | 2.9ms | 0.0% | 0us | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:432` |
| 0.0% | 2.9ms | 0.0% | 0us | `claudeInPlace` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:67` |
| 0.0% | 2.9ms | 0.0% | 0us | `turnFoldStyle` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:70` |
| 0.0% | 2.9ms | 0.0% | 2.9ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:288` |
| 0.0% | 2.9ms | 0.0% | 2.9ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11991` |
| 0.0% | 2.9ms | 0.0% | 0us | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4196` |
| 0.0% | 2.9ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:284` |
| 0.0% | 2.9ms | 0.0% | 2.9ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3908` |
| 0.0% | 2.9ms | 0.0% | 2.0ms | `isWorkNarration` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5007` |
| 0.0% | 2.8ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1787` |
| 0.0% | 2.5ms | 0.0% | 1.3ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4337` |
| 0.0% | 2.5ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10279` |
| 0.0% | 2.5ms | 0.0% | 0us | `continuationStart` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4248` |
| 0.0% | 2.5ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10583` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11168` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `isArray` | `[native code]` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11861` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1647` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3443` |
| 0.0% | 2.4ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2723` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:191` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `answeringPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1349` |
| 0.0% | 2.4ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10354` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `runningCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4659` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `rowMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 2.4ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10367` |
| 0.0% | 2.4ms | 0.0% | 1.1ms | `recordedPromptParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/inlinePrompt.ts:181` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `lastWalkthrough` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/walkthroughModel.ts:159` |
| 0.0% | 2.4ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10776` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `commandsFromUpdate` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/slashCommands.ts` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:305` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `firstDateUnchanged` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.3ms | 0.0% | 1.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2543` |
| 0.0% | 2.3ms | 0.0% | 1.1ms | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2026` |
| 0.0% | 2.3ms | 0.0% | 1.2ms | `tool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:488` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `startedTasks` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:18` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `subagentsLeft` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:267` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `noteNotRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:129` |
| 0.0% | 2.3ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4839` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1461` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `listGrouped` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/needsYou/asks.ts:110` |
| 0.0% | 2.3ms | 0.0% | 1.2ms | `turnChangedFiles` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:397` |
| 0.0% | 2.3ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12016` |
| 0.0% | 2.3ms | 0.0% | 1.1ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11758` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:506` |
| 0.0% | 2.3ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10576` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:349` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11756` |
| 0.0% | 2.3ms | 0.0% | 1.2ms | `isStatusRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2748` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `settleOptimisticPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/queue.ts:547` |
| 0.0% | 2.3ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10314` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `isEditCard` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2770` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `toolDiffs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 2.3ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11891` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10813` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `has` | `[native code]` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `isTurnPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:885` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `observeWorking` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 2.3ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2414` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11153` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `wallSpan` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts` |
| 0.0% | 2.2ms | 0.0% | 0us | `headsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1937` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `notedLiveShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3673` |
| 0.0% | 2.2ms | 0.0% | 0us | `noticeOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:81` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4927` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `hiddenInBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `staysOut` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3405` |
| 0.0% | 2.2ms | 0.0% | 0us | `mergeThoughts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts:39` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `noteChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:465` |
| 0.0% | 2.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10278` |
| 0.0% | 2.2ms | 0.0% | 1.2ms | `bgDoneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/bgDoneNotice.ts:21` |
| 0.0% | 2.2ms | 0.0% | 0us | `withoutDrafts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3583` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `nativeBefore` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:17297` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4930` |
| 0.0% | 2.2ms | 0.0% | 0us | `isLiveStep` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1888` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5014` |
| 0.0% | 2.2ms | 0.0% | 1.2ms | `repliesInFold` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1919` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `split` | `[native code]` |
| 0.0% | 2.2ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2928` |
| 0.0% | 2.2ms | 0.0% | 1.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12011` |
| 0.0% | 2.2ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1998` |
| 0.0% | 2.2ms | 0.0% | 0us | `livesUnderHeader` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4147` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/composerStatusModel.ts:162` |
| 0.0% | 2.2ms | 0.0% | 0us | `readComposerStatus` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/composerStatusModel.ts:203` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:275` |
| 0.0% | 2.2ms | 0.0% | 0us | `replay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2210` |
| 0.0% | 2.2ms | 0.0% | 0us | `AcpmuxDirectClient` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2064` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `emit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11609` |
| 0.0% | 2.2ms | 0.0% | 0us | `agentSigned` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:958` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4641` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `stopSeesTurnOpen` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9372` |
| 0.0% | 2.2ms | 0.0% | 0us | `incomingPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:363` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `senderProven` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:335` |
| 0.0% | 2.2ms | 0.0% | 0us | `replay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2215` |
| 0.0% | 2.2ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2710` |
| 0.0% | 2.2ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:325` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `lastWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:147` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4858` |
| 0.0% | 2.2ms | 0.0% | 0us | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:558` |
| 0.0% | 2.2ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1496` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `endedBackgroundTurns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3260` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:41` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:289` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11961` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3012` |
| 0.0% | 2.2ms | 0.0% | 0us | `isWorkNarration` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5009` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:181` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `readMember` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts` |
| 0.0% | 2.2ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2934` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `/~resume-\d+$/` | `[native code]` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `isIncomingLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:446` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `withoutReadWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.1ms | 0.0% | 953us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:800` |
| 0.0% | 2.1ms | 0.0% | 924us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2717` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `dropOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:604` |
| 0.0% | 2.1ms | 0.0% | 0us | `isEdit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:359` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2961` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `githubConnectNeed` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/githubConnect.ts:184` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:56` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:982` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `dropOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:605` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `turnChangedFiles` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:366` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10891` |
| 0.0% | 2.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10577` |
| 0.0% | 2.1ms | 0.0% | 954us | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:18` |
| 0.0% | 2.1ms | 0.0% | 1.1ms | `takeChangedProgress` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:91` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:173` |
| 0.0% | 2.1ms | 0.0% | 0us | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:563` |
| 0.0% | 2.1ms | 0.0% | 0us | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:285` |
| 0.0% | 2.1ms | 0.0% | 1.1ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4211` |
| 0.0% | 2.1ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2712` |
| 0.0% | 2.1ms | 0.0% | 0us | `afterHead` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/relayEnvelope.ts:69` |
| 0.0% | 2.1ms | 0.0% | 0us | `withoutRelayLabelOfMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/relayEnvelope.ts:98` |
| 0.0% | 2.1ms | 0.0% | 0us | `incomingPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:364` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:507` |
| 0.0% | 2.1ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2679` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11723` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3937` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `readMcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:66` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2963` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `noteNotRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:127` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10726` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `idleCompactingLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `fromAgent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10680` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `wokenUnderFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1963` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `notedLiveShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3671` |
| 0.0% | 2.0ms | 0.0% | 924us | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:128` |
| 0.0% | 2.0ms | 0.0% | 1.0ms | `unwrap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:157` |
| 0.0% | 2.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10648` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4351` |
| 0.0% | 2.0ms | 0.0% | 0us | `fold` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1724` |
| 0.0% | 2.0ms | 0.0% | 0us | `isLineRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2866` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1144` |
| 0.0% | 2.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9962` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:99` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `finish` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts` |
| 0.0% | 2.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10531` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:27` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `gapScaleOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/transcriptLook.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:348` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.0ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4172` |
| 0.0% | 2.0ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1566` |
| 0.0% | 2.0ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1973` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2531` |
| 0.0% | 2.0ms | 0.0% | 0us | `citeBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9479` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:36` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `keptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:96` |
| 0.0% | 1.9ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:3459` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `headsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.9ms | 0.0% | 0us | `turnArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1378` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2546` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4408` |
| 0.0% | 1.9ms | 0.0% | 0us | `drawsNoWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5151` |
| 0.0% | 1.9ms | 0.0% | 1.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11930` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:249` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `hatSaysEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:144` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `livesUnderHeader` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `isAnswer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `footerEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2960` |
| 0.0% | 1.9ms | 0.0% | 0us | `background` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:526` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:387` |
| 0.0% | 1.9ms | 0.0% | 0us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11725` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `taskGoal` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/goal.ts:65` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:292` |
| 0.0% | 1.9ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2468` |
| 0.0% | 1.9ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10478` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3352` |
| 0.0% | 1.8ms | 0.0% | 1.8ms | `end` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts` |
| 0.0% | 1.8ms | 0.0% | 1.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12025` |
| 0.0% | 1.8ms | 0.0% | 1.8ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:563` |
| 0.0% | 1.8ms | 0.0% | 1.8ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1445` |
| 0.0% | 1.8ms | 0.0% | 905us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11893` |
| 0.0% | 1.8ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2927` |
| 0.0% | 1.8ms | 0.0% | 1.8ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2310` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `isCompletedPlumbingTool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/hiddenTools.ts:25` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `heightAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `citeBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.3ms | 0.0% | 0us | `agentSigned` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:956` |
| 0.0% | 1.3ms | 0.0% | 0us | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:441` |
| 0.0% | 1.3ms | 0.0% | 0us | `labelledFirst` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:891` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `/^\[from ([^\]\n]{1,110})\]\s+(\S[\s\S]*)$/` | `[native code]` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:981` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:767` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `offerResult` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:58` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `steerDialogueIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5063` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `tailMidTurnShown` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4188` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `namedFirst` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:909` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `tailGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:101` |
| 0.0% | 1.2ms | 0.0% | 0us | `openBefore` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/backgroundSpans.ts:73` |
| 0.0% | 1.2ms | 0.0% | 0us | `promptEndsBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:1913` |
| 0.0% | 1.2ms | 0.0% | 0us | `openBackgroundsBefore` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:175` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4832` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:259` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `withTailAnswers` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `mcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:56` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2922` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11894` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:864` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:112` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:73` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `noticeOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts` |
| 0.0% | 1.2ms | 0.0% | 0us | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11163` |
| 0.0% | 1.2ms | 0.0% | 0us | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:858` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:196` |
| 0.0% | 1.2ms | 0.0% | 0us | `foldSegments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1946` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `/(^\|[ \t;&\|])#.*$/gm` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10350` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `offersShown` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/offer/offersShown.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1999` |
| 0.0% | 1.2ms | 0.0% | 0us | `resultTokenSplit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/tokenSplit.ts:83` |
| 0.0% | 1.2ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:954` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2551` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `placeSince` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:5280` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:695` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1516` |
| 0.0% | 1.2ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2933` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `prompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:135` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2867` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:350` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `memberOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:171` |
| 0.0% | 1.2ms | 0.0% | 0us | `currentLanguage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts:79` |
| 0.0% | 1.2ms | 0.0% | 0us | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:178` |
| 0.0% | 1.2ms | 0.0% | 0us | `liveShellLabel` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4726` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `followWindow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts:69` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isSystemSender` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:62` |
| 0.0% | 1.2ms | 0.0% | 0us | `provenanceNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:195` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4402` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/wrapUp.ts` |
| 0.0% | 1.2ms | 0.0% | 0us | `liveWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3848` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceLiveState` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.2ms | 0.0% | 0us | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:282` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `endsWith` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:333` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4583` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `at` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:392` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `think` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 0us | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1135` |
| 0.0% | 1.2ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:831` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `test` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `hidesEveryCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isWorkNarration` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5006` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `staysOut` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3440` |
| 0.0% | 1.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10317` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `toolDiffs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:20` |
| 0.0% | 1.2ms | 0.0% | 0us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11759` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `laneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneReport.ts:308` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnChangedFiles` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:371` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `foldedBackgroundIds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts:174` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:800` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `nextStepAsk` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/nextStepAsk.ts:80` |
| 0.0% | 1.2ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2461` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3564` |
| 0.0% | 1.2ms | 0.0% | 0us | `senderRecord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/senderIdentity.ts:64` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `word` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/senderIdentity.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isLiveLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1881` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:152` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10012` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceLiveState` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9073` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isDraftCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/toolGroups.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4286` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `toLowerCase` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `statusEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2808` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `summaryExtraFolders` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/extraFolders.ts` |
| 0.0% | 1.2ms | 0.0% | 0us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11717` |
| 0.0% | 1.2ms | 0.0% | 0us | `reduce` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 0us | `foldedRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:172` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:172` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `steerDialogueIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5067` |
| 0.0% | 1.2ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2929` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2879` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `keptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:100` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceAgentPair` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentPairs.ts` |
| 0.0% | 1.2ms | 0.0% | 0us | `startsFold` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1914` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `splitsFold` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1904` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4380` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `usageStatsOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/usageStats.ts:57` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `background` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:521` |
| 0.0% | 1.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10490` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `unsentTaken` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.2ms | 0.0% | 0us | `(module)` | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-26990c5760/real/webviews/node_modules/marked/lib/marked.esm.js:14` |
| 0.0% | 1.2ms | 0.0% | 0us | `replace` | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-26990c5760/real/webviews/node_modules/marked/lib/marked.esm.js:13` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3523` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `hasTimestamp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isTurnPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:883` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:12` |
| 0.0% | 1.2ms | 0.0% | 0us | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:250` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:37` |
| 0.0% | 1.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10738` |
| 0.0% | 1.2ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2610` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `receivedAgentMessages` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `subagentsLeft` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1361` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:192` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10671` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `continuationStart` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4252` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `editsCard` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3382` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4860` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4223` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `recordedAgentText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:300` |
| 0.0% | 1.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10486` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `noteChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:468` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `commandSaid` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/commandActions.ts:1283` |
| 0.0% | 1.1ms | 0.0% | 0us | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4633` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isInteger` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.1ms | 0.0% | 0us | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:106` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `visit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `unwrap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:159` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4441` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `settingArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/hostSettings.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:634` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `canonicalOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:323` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `wokenUnderFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2908` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `latestRunSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4906` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `canonicalOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:48` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2944` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:38` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `offerResult` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:60` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2215` |
| 0.0% | 1.1ms | 0.0% | 0us | `agentSigned` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:960` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2214` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isCodexSleep` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/hiddenTools.ts` |
| 0.0% | 1.1ms | 0.0% | 0us | `shownNoticeBody` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:74` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `/(?<!<)<<-?[ \t]*(['"]?)([A-Za-z_]\w*)\1([^\n]*)\n[\s\S]*?\n[ \t]*\2(?=[ \t]*(?:\n\|$))/g` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 0us | `saysTitle` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:389` |
| 0.0% | 1.1ms | 0.0% | 0us | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:47` |
| 0.0% | 1.1ms | 0.0% | 0us | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1635` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `markAgent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/perf.ts:452` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `keptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:87` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4361` |
| 0.0% | 1.1ms | 0.0% | 0us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11738` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4276` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `usageLimitsOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/usageLimits.ts:22` |
| 0.0% | 1.1ms | 0.0% | 0us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11737` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `resultTokenSplit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/tokenSplit.ts:77` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `foldedWithoutWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 1.1ms | 0.0% | 0us | `prompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:136` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11753` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3360` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:952` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `Uint8Array` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `stoppingOpens` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `imagesFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:299` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10667` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2665` |
| 0.0% | 1.1ms | 0.0% | 0us | `backgroundEnds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:537` |
| 0.0% | 1.1ms | 0.0% | 0us | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:859` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9980` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `splice` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1969` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:394` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnTotals` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11282` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnFoldStyle` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:71` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:403` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3336` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1398` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `entries` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `gridScale` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2570` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `stopSeesTurnOpen` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:699` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2436` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `compactedSteer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3999` |
| 0.0% | 1.1ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2931` |
| 0.0% | 1.1ms | 0.0% | 0us | `turnTotals` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11277` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `headsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1938` |
| 0.0% | 1.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10737` |
| 0.0% | 1.1ms | 0.0% | 0us | `withSender` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:391` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `senderRecord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/senderIdentity.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2988` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `startedTasks` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:19` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isLastFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `compactPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 0us | `footerEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2958` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `/[.!?](?:\s+\|$)/` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4873` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1405` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts` |
| 0.0% | 1.1ms | 0.0% | 0us | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:255` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `endsTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:432` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12015` |
| 0.0% | 1.1ms | 0.0% | 0us | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:87` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `drawsNothing` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `boxLength` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11980` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isButtonFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4268` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:386` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2522` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:148` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `resultTokenSplit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/tokenSplit.ts:84` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `end` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:380` |
| 0.0% | 1.1ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2536` |
| 0.0% | 1.0ms | 0.0% | 0us | `relayEnvelope` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/relayEnvelope.ts:38` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `indexOf` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1724` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:31` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:627` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `clearPlanScope` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/planScopeDriftStore.ts:75` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11139` |
| 0.0% | 1.0ms | 0.0% | 0us | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:194` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `stringValue` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:6` |
| 0.0% | 1.0ms | 0.0% | 0us | `callDescription` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:218` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isContinuationFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `trim` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `answeringPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10371` |
| 0.0% | 1.0ms | 0.0% | 0us | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:193` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shellCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isRetryContinuation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/retryState.ts:189` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4422` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2898` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `/(?:^\|[_./:\s])(?:html_)?render(?:\s*\([^)]*\))?$/i` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `tailMidTurnShown` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:8710` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `inputIsFresh` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/tokenSplit.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `resultTokenSplit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/tokenSplit.ts:80` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `chatThread` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `continuationStart` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isAgentPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2156` |
| 0.0% | 1.0ms | 0.0% | 0us | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:855` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `pauseAssistantSegment` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11572` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `compaction` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:611` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11017` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10970` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `toolEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `ownerRecord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `fromAgent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:328` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `startedTasks` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:21` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10599` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11119` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `openMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:329` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:444` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `hidesContinuedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1446` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `clearPlanScope` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/planScopeDriftStore.ts:76` |
| 0.0% | 1.0ms | 0.0% | 0us | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:581` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `pauseAssistantSegment` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11571` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `ownerRecord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:318` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4433` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `withoutAssignments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:139` |
| 0.0% | 1.0ms | 0.0% | 0us | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:303` |
| 0.0% | 1.0ms | 0.0% | 0us | `reduceLiveState` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9341` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `liveWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3849` |
| 0.0% | 1.0ms | 0.0% | 0us | `keepsReplyRoom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2735` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isBeforeFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2740` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `text` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/bgDoneNotice.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `withRecipient` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10393` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `noticeRowText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:395` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `/\s+/` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `withTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:66` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isStepRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2020` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `promptCountAwaited` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:16714` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2021` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeAs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:332` |
| 0.0% | 1.0ms | 0.0% | 0us | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:435` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:254` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `landSteer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isEditCard` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `laneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneReport.ts:318` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `placeSince` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:177` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `ChatSource` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rows/chatSource.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:5790` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `visit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:300` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `usageStatsOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/usageStats.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isPlumbingCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/hiddenTools.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:449` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `opensBackgroundTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isStatusKind` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2759` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10510` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `imagesFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:298` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `footerAfter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `/"(?:[^"\\]\|\\.)*"\|'[^']*'/g` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2932` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:570` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `stopSeesTurnOpen` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9371` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:253` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11764` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `permissionModes` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/permissionModes.ts:21` |
| 0.0% | 1.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10324` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10976` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11755` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:562` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3369` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4418` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10995` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `footerEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `workedHeadGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:274` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isReceivedLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:44` |
| 0.0% | 1.0ms | 0.0% | 0us | `readMember` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:82` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `rowGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:288` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `idleCompactingLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4433` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `continuationStart` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4242` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `steeredAsk` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2039` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:345` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `dropOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:589` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:144` |
| 0.0% | 1.0ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:641` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3914` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `endAssistantSegment` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:282` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `earlierRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4828` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2699` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11882` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `MessagePlacement` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:18` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `afterSends` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4495` |
| 0.0% | 999us | 0.0% | 0us | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4312` |
| 0.0% | 999us | 0.0% | 999us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2291` |
| 0.0% | 998us | 0.0% | 998us | `observeWorking` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11628` |
| 0.0% | 997us | 0.0% | 997us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1547` |
| 0.0% | 995us | 0.0% | 0us | `bareSender` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/senderIdentity.ts:41` |
| 0.0% | 995us | 0.0% | 0us | `withSender` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:392` |
| 0.0% | 995us | 0.0% | 995us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4843` |
| 0.0% | 994us | 0.0% | 994us | `chatThread` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:8791` |
| 0.0% | 994us | 0.0% | 994us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts` |
| 0.0% | 993us | 0.0% | 993us | `withTailAnswers` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3224` |
| 0.0% | 990us | 0.0% | 990us | `markRecovered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 989us | 0.0% | 989us | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:419` |
| 0.0% | 987us | 0.0% | 987us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10640` |
| 0.0% | 985us | 0.0% | 985us | `serialOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts` |
| 0.0% | 985us | 0.0% | 0us | `noticeBody` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:217` |
| 0.0% | 982us | 0.0% | 982us | `sessionEntryList` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11633` |
| 0.0% | 979us | 0.0% | 979us | `Float64Array` | `[native code]` |
| 0.0% | 978us | 0.0% | 978us | `foldedBackgroundIds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 977us | 0.0% | 977us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4910` |
| 0.0% | 976us | 0.0% | 976us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5015` |
| 0.0% | 975us | 0.0% | 0us | `githubConnectNeed` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/githubConnect.ts:186` |
| 0.0% | 975us | 0.0% | 975us | `settingsAskCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/githubConnect.ts` |
| 0.0% | 972us | 0.0% | 972us | `afterSends` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 972us | 0.0% | 972us | `autoResumeAttempt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/autoResumeStatus.ts:11` |
| 0.0% | 972us | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10282` |
| 0.0% | 971us | 0.0% | 971us | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4552` |
| 0.0% | 970us | 0.0% | 970us | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:62` |
| 0.0% | 970us | 0.0% | 970us | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4629` |
| 0.0% | 970us | 0.0% | 970us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10836` |
| 0.0% | 969us | 0.0% | 969us | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:426` |
| 0.0% | 968us | 0.0% | 968us | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:320` |
| 0.0% | 967us | 0.0% | 967us | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2068` |
| 0.0% | 966us | 0.0% | 966us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10746` |
| 0.0% | 965us | 0.0% | 965us | `lastWalkthrough` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/walkthroughModel.ts` |
| 0.0% | 964us | 0.0% | 0us | `provenanceNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:196` |
| 0.0% | 963us | 0.0% | 963us | `turnStopCause` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 962us | 0.0% | 962us | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:78` |
| 0.0% | 962us | 0.0% | 962us | `staysOut` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3403` |
| 0.0% | 960us | 0.0% | 960us | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts` |
| 0.0% | 959us | 0.0% | 959us | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:559` |
| 0.0% | 957us | 0.0% | 957us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9906` |
| 0.0% | 955us | 0.0% | 955us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10694` |
| 0.0% | 955us | 0.0% | 955us | `out` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 955us | 0.0% | 955us | `showsTimestamp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts` |
| 0.0% | 953us | 0.0% | 953us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/perf.ts:330` |
| 0.0% | 953us | 0.0% | 0us | `AcpmuxPerf` | `[native code]` |
| 0.0% | 953us | 0.0% | 0us | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/perf.ts:703` |
| 0.0% | 952us | 0.0% | 952us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11726` |
| 0.0% | 952us | 0.0% | 952us | `view` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rows/chatSource.ts` |
| 0.0% | 952us | 0.0% | 952us | `headsOwnTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 951us | 0.0% | 0us | `namedFirst` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:911` |
| 0.0% | 950us | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11032` |
| 0.0% | 949us | 0.0% | 0us | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:556` |
| 0.0% | 949us | 0.0% | 949us | `renderCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/renderCall.ts:46` |
| 0.0% | 948us | 0.0% | 948us | `isLineRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 947us | 0.0% | 947us | `liveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 942us | 0.0% | 942us | `relayEnvelope` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/relayEnvelope.ts:37` |
| 0.0% | 939us | 0.0% | 939us | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:342` |
| 0.0% | 939us | 0.0% | 939us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1463` |
| 0.0% | 938us | 0.0% | 938us | `isCompletedPlumbingTool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/hiddenTools.ts` |
| 0.0% | 936us | 0.0% | 936us | `appendLaneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts` |
| 0.0% | 933us | 0.0% | 933us | `startedTasks` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:20` |
| 0.0% | 933us | 0.0% | 933us | `get` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts:28` |
| 0.0% | 932us | 0.0% | 932us | `readMember` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:98` |
| 0.0% | 932us | 0.0% | 932us | ````/\?\|```\|~~~\|\n\s*\n\|^\s*(?:[-*+]\|\d+[.)])\s\|\]\(\|https?:\/\//m```` | `[native code]` |
| 0.0% | 931us | 0.0% | 931us | `foldedRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:193` |
| 0.0% | 931us | 0.0% | 931us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10742` |
| 0.0% | 925us | 0.0% | 925us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:719` |
| 0.0% | 922us | 0.0% | 922us | `isStatusKind` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2762` |
| 0.0% | 919us | 0.0% | 919us | `sentByChief` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:667` |
| 0.0% | 918us | 0.0% | 918us | `namedIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 917us | 0.0% | 917us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:243` |
| 0.0% | 917us | 0.0% | 917us | `steeredAsk` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 917us | 0.0% | 917us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11918` |
| 0.0% | 916us | 0.0% | 916us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts:180` |
| 0.0% | 916us | 0.0% | 916us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10945` |
| 0.0% | 915us | 0.0% | 915us | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:126` |
| 0.0% | 909us | 0.0% | 909us | `getTime` | `[native code]` |
| 0.0% | 907us | 0.0% | 907us | `harnessIntoStretches` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 907us | 0.0% | 907us | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4324` |
| 0.0% | 906us | 0.0% | 906us | `harnessIntoStretches` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2186` |
| 0.0% | 904us | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10487` |
| 0.0% | 899us | 0.0% | 899us | `isQuietThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts` |
| 0.0% | 898us | 0.0% | 898us | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:48` |
| 0.0% | 895us | 0.0% | 895us | `/\.{3,}\|\u2026/g` | `[native code]` |
| 0.0% | 893us | 0.0% | 893us | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:349` |
| 0.0% | 889us | 0.0% | 0us | `isWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1787` |
| 0.0% | 880us | 0.0% | 880us | `answeredInChat` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9709` |
| 0.0% | 880us | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10411` |

## Function Details

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:913` | Self: 10.6% (2.10s) | Total: 10.6% (2.10s) | Samples: 1905

**Called by:**
- `emitNow` (1905)

### `backgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11180` | Self: 9.7% (1.92s) | Total: 9.7% (1.92s) | Samples: 1742

**Called by:**
- `markBackgroundCall` (1742)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:956` | Self: 7.2% (1.43s) | Total: 7.2% (1.43s) | Samples: 1298

**Called by:**
- `advance` (1303)

**Calls:**
- `push` (5)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:720` | Self: 4.9% (980.1ms) | Total: 5.0% (990.4ms) | Samples: 890

**Called by:**
- `advance` (899)

**Calls:**
- `slice` (9)

### `slice`
`[native code]` | Self: 4.4% (880.0ms) | Total: 4.4% (880.0ms) | Samples: 791

**Called by:**
- `turnViewFrom` (337)
- `turnViewFrom` (168)
- `turnViewFrom` (144)
- `turnViewFrom` (112)
- `retainVisibleReplies` (19)
- `turnViewFrom` (9)
- `lex` (1)
- `unwrap` (1)

### `freshLayoutArrays`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4072` | Self: 3.5% (703.6ms) | Total: 3.5% (703.6ms) | Samples: 639

**Called by:**
- `layoutConversation` (639)

### `set`
`[native code]` | Self: 3.4% (689.3ms) | Total: 3.4% (689.3ms) | Samples: 621

**Called by:**
- `copyLayoutRows` (217)
- `copyLayoutRows` (205)
- `copyLayoutRows` (165)
- `copyLayoutRows` (34)

### `freshLayoutArrays`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4070` | Self: 3.2% (641.0ms) | Total: 3.2% (642.0ms) | Samples: 574

**Called by:**
- `layoutConversation` (575)

**Calls:**
- `Float64Array` (1)

### `freshLayoutArrays`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4073` | Self: 3.2% (637.0ms) | Total: 3.2% (637.0ms) | Samples: 575

**Called by:**
- `layoutConversation` (575)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:958` | Self: 2.4% (477.9ms) | Total: 2.4% (477.9ms) | Samples: 438

**Called by:**
- `advance` (438)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:791` | Self: 2.3% (474.7ms) | Total: 2.3% (474.7ms) | Samples: 428

**Called by:**
- `advance` (428)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:839` | Self: 2.0% (410.3ms) | Total: 2.1% (420.8ms) | Samples: 365

**Called by:**
- `advance` (375)

**Calls:**
- `showsTimestamp` (5)
- `showsTimestamp` (4)
- `showsTimestamp` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:793` | Self: 1.9% (376.0ms) | Total: 1.9% (376.0ms) | Samples: 342

**Called by:**
- `advance` (342)

### `copyDataProperties`
`[native code]` | Self: 1.3% (266.2ms) | Total: 1.3% (266.2ms) | Samples: 240

**Called by:**
- `layoutConversation` (16)
- `turnViewFrom` (10)
- `emitNow` (10)
- `update` (10)
- `appendThought` (6)
- `emitNow` (6)
- `shapeTurn` (5)
- `emitNow` (5)
- `shapeLiveRows` (5)
- `emitNow` (4)
- `emitNow` (4)
- `emitNow` (4)
- `emitNow` (4)
- `shapeTurn` (4)
- `reduceEvent` (4)
- `turnViewFrom` (4)
- `layoutConversation` (4)
- `reduceEvent` (4)
- `emitNow` (4)
- `emitNow` (4)
- `emitNow` (4)
- `emitNow` (3)
- `emitNow` (3)
- `emitNow` (3)
- `emitNow` (3)
- `emitNow` (3)
- `shapeTurn` (3)
- `shapeTurn` (3)
- `appendThought` (3)
- `reduceEvent` (3)
- `publishedSummary` (3)
- `layoutConversation` (3)
- `backgroundTask` (2)
- `mergeToolItem` (2)
- `reduceEvent` (2)
- `emitNow` (2)
- `shapeTurn` (2)
- `emitNow` (2)
- `citeBackground` (2)
- `emitNow` (2)
- `mergeToolItem` (2)
- `emitNow` (2)
- `emitNow` (2)
- `(anonymous)` (2)
- `emitNow` (2)
- `markBackgroundCall` (2)
- `reduceEvent` (2)
- `emitNow` (2)
- `emitNow` (2)
- `shapeTurn` (2)
- `reduceEvent` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `mergeToolItem` (2)
- `emitNow` (2)
- `(anonymous)` (1)
- `shapeTurn` (1)
- `tool` (1)
- `publishedSummary` (1)
- `reduceEvent` (1)
- `publishedSummary` (1)
- `shapeTurn` (1)
- `publishedSummary` (1)
- `shapeTurn` (1)
- `turnViewFrom` (1)
- `emitNow` (1)
- `reduceEvent` (1)
- `shapeTurn` (1)
- `reduceEvent` (1)
- `markBackgroundCall` (1)
- `reduceEvent` (1)
- `shapeTurn` (1)
- `resultTokenSplit` (1)
- `shapeTurn` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `shapeTurn` (1)
- `emitNow` (1)
- `mergeToolItem` (1)
- `shapeTurn` (1)
- `mergeToolItem` (1)

### `subarray`
`[native code]` | Self: 1.2% (241.2ms) | Total: 1.2% (241.2ms) | Samples: 220

**Called by:**
- `copyLayoutRows` (85)
- `copyLayoutRows` (51)
- `copyLayoutRows` (45)
- `copyLayoutRows` (39)

### `backgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11182` | Self: 0.9% (184.2ms) | Total: 1.0% (207.4ms) | Samples: 166

**Called by:**
- `markBackgroundCall` (187)

**Calls:**
- `forEach` (21)

### `filter`
`[native code]` | Self: 0.9% (181.9ms) | Total: 1.6% (317.3ms) | Samples: 163

**Called by:**
- `shapeLiveTurn` (51)
- `visibleToolItems` (36)
- `toolFindings` (25)
- `shapeTurn` (22)
- `read` (20)
- `(anonymous)` (15)
- `landSteer` (15)
- `shapedTurn` (14)
- `shapedTurn` (12)
- `reduceEvent` (11)
- `shapeTurn` (11)
- `shapedTurn` (10)
- `shapeTurn` (6)
- `turnViewFrom` (6)
- `turnCopyParts` (5)
- `toolDiffs` (4)
- `liveClock` (4)
- `replay` (4)
- `steps` (3)
- `turnViewFrom` (2)
- `withoutDrafts` (2)
- `isWorkNarration` (2)
- `shapeTurn` (2)
- `openBefore` (1)
- `foldSegments` (1)
- `turnViewFrom` (1)

**Calls:**
- `(anonymous)` (43)
- `(anonymous)` (23)
- `(anonymous)` (18)
- `(anonymous)` (10)
- `(anonymous)` (5)
- `(anonymous)` (5)
- `(anonymous)` (4)
- `(anonymous)` (3)
- `(anonymous)` (2)
- `isEdit` (2)
- `(anonymous)` (2)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)

### `with`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:54` | Self: 0.7% (145.1ms) | Total: 0.7% (145.1ms) | Samples: 131

**Called by:**
- `nextSeq` (131)

### `importModule`
`[native code]` | Self: 0.6% (125.6ms) | Total: 0.6% (125.6ms) | Samples: 83

**Called by:**
- `(module)` (83)

### `freshLayoutArrays`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4071` | Self: 0.5% (114.2ms) | Total: 0.5% (115.4ms) | Samples: 104

**Called by:**
- `layoutConversation` (105)

**Calls:**
- `Uint8Array` (1)

### `anonymous`
`[native code]` | Self: 0.5% (111.2ms) | Total: 0.5% (111.2ms) | Samples: 1

**Called by:**
- `require` (1)

### `some`
`[native code]` | Self: 0.5% (103.3ms) | Total: 1.0% (197.9ms) | Samples: 92

**Called by:**
- `keepsRow` (35)
- `reduceEvent` (16)
- `liveWait` (10)
- `withoutWrapUp` (8)
- `withoutReadWork` (8)
- `reduceEvent` (7)
- `turnViewFrom` (7)
- `retainVisibleReplies` (7)
- `foldSegments` (6)
- `liveFoldHidesWork` (6)
- `repliesIn` (6)
- `shapeTurn` (5)
- `startsSession` (4)
- `turnWork` (4)
- `liveFoldHidesWork` (4)
- `shapeLiveTurn` (4)
- `out` (4)
- `foldBackgroundTurns` (3)
- `shapeTurn` (3)
- `livesUnderHeader` (3)
- `withoutHatEnds` (3)
- `answerAt` (3)
- `mergeThoughts` (2)
- `liveFoldHidesWork` (2)
- `isEdit` (2)
- `answerAt` (2)
- `shapedTurn` (2)
- `reduceEvent` (2)
- `(anonymous)` (2)
- `continuationStart` (2)
- `turnViewFrom` (1)
- `reduceEvent` (1)
- `(anonymous)` (1)
- `isWork` (1)
- `shape` (1)

**Calls:**
- `(anonymous)` (29)
- `(anonymous)` (18)
- `(anonymous)` (5)
- `(anonymous)` (5)
- `(anonymous)` (4)
- `(anonymous)` (3)
- `(anonymous)` (3)
- `(anonymous)` (3)
- `hatSaysEnd` (2)
- `repliesInFold` (2)
- `shows` (2)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `shows` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)

### `withTail`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:69` | Self: 0.5% (101.8ms) | Total: 0.5% (101.8ms) | Samples: 91

**Called by:**
- `nextSeq` (91)

### `rowEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2946` | Self: 0.4% (96.7ms) | Total: 0.6% (136.0ms) | Samples: 84

**Called by:**
- `layoutConversation` (79)
- `layoutConversation` (30)
- `layoutConversation` (10)

**Calls:**
- `statusEdge` (27)
- `statusEdge` (7)
- `statusEdge` (1)

### `find`
`[native code]` | Self: 0.4% (79.3ms) | Total: 0.6% (118.8ms) | Samples: 70

**Called by:**
- `agentKey` (56)
- `lex` (22)
- `shapeTurn` (12)
- `gridLength` (4)
- `reduceEvent` (3)
- `shapeTurn` (3)
- `withRetry` (2)
- `carryOpenCalls` (2)

**Calls:**
- `(anonymous)` (18)
- `(anonymous)` (6)
- `isFinalAnswer` (5)
- `(anonymous)` (2)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:94` | Self: 0.3% (72.4ms) | Total: 0.3% (72.4ms) | Samples: 65

**Called by:**
- `turnArms` (9)
- `foldBackgroundRuns` (9)
- `turnViewFrom` (8)
- `shapeTurn` (7)
- `foldsInOrder` (6)
- `offersShown` (5)
- `turnViewFrom` (3)
- `claudeInPlace` (3)
- `turnArms` (3)
- `umbrellaSteers` (3)
- `livesUnderHeader` (2)
- `turnArms` (2)
- `turnArms` (2)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)

### `messageRunFoldLook`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:240` | Self: 0.3% (60.8ms) | Total: 0.3% (60.8ms) | Samples: 54

**Called by:**
- `foldMessageRuns` (54)

### `rowGridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.2% (56.8ms) | Total: 0.2% (56.8ms) | Samples: 52

**Called by:**
- `gridMark` (52)

### `compactionRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:622` | Self: 0.2% (54.2ms) | Total: 0.2% (54.2ms) | Samples: 48

**Called by:**
- `settleCompactions` (37)
- `reduceEvent` (10)
- `reduceEvent` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.2% (53.6ms) | Total: 0.2% (53.6ms) | Samples: 47

**Called by:**
- `some` (29)
- `flatIntoArrayWithCallback` (5)
- `filter` (4)
- `map` (4)
- `findIndex` (2)
- `find` (2)
- `every` (1)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:347` | Self: 0.2% (53.3ms) | Total: 19.2% (3.81s) | Samples: 47

**Called by:**
- `(module)` (3448)

**Calls:**
- `layoutConversation` (2759)
- `layoutConversation` (164)
- `layoutConversation` (106)
- `layoutConversation` (53)
- `layoutConversation` (43)
- `layoutConversation` (34)
- `layoutConversation` (28)
- `layoutConversation` (28)
- `layoutConversation` (24)
- `layoutConversation` (24)
- `layoutConversation` (23)
- `layoutConversation` (16)
- `layoutConversation` (14)
- `layoutConversation` (11)
- `layoutConversation` (10)
- `layoutConversation` (9)
- `layoutConversation` (8)
- `layoutConversation` (7)
- `layoutConversation` (6)
- `layoutConversation` (6)
- `layoutConversation` (6)
- `layoutConversation` (4)
- `layoutConversation` (4)
- `layoutConversation` (3)
- `layoutConversation` (3)
- `layoutConversation` (2)
- `layoutConversation` (1)
- `layoutConversation` (1)
- `layoutConversation` (1)
- `layoutConversation` (1)
- `layoutConversation` (1)
- `layoutConversation` (1)

### `isBareAgentText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:22` | Self: 0.2% (50.5ms) | Total: 0.3% (60.7ms) | Samples: 47

**Called by:**
- `isVisiblyEmptyMessage` (55)
- `isVisiblyEmptyMessage` (1)

**Calls:**
- `isVisiblyEmptyText` (9)

### `compactionRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:623` | Self: 0.2% (45.9ms) | Total: 0.2% (45.9ms) | Samples: 41

**Called by:**
- `settleCompactions` (33)
- `reduceEvent` (8)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1442` | Self: 0.2% (45.5ms) | Total: 0.2% (46.8ms) | Samples: 42

**Called by:**
- `turnViewFrom` (43)

**Calls:**
- `Date` (1)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:549` | Self: 0.2% (45.2ms) | Total: 0.2% (46.3ms) | Samples: 40

**Called by:**
- `reduceEvent` (25)
- `reduceEvent` (16)

**Calls:**
- `has` (1)

### `Set`
`[native code]` | Self: 0.2% (44.0ms) | Total: 0.2% (44.0ms) | Samples: 38

**Called by:**
- `retainVisibleReplies` (34)
- `shapeTurn` (3)
- `settleNextSteps` (1)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:560` | Self: 0.2% (43.1ms) | Total: 0.2% (43.1ms) | Samples: 39

**Called by:**
- `reduceEvent` (39)

### `sameShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1648` | Self: 0.2% (42.4ms) | Total: 0.3% (66.9ms) | Samples: 38

**Called by:**
- `steadyRows` (60)

**Calls:**
- `sameShape` (21)
- `sameShape` (1)

### `navigatorLanguages`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/pages/shared/appLanguage.ts` | Self: 0.2% (42.2ms) | Total: 0.2% (42.2ms) | Samples: 1

**Called by:**
- `paneLanguage` (1)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:212` | Self: 0.2% (42.1ms) | Total: 0.3% (73.2ms) | Samples: 39

**Called by:**
- `withSubagentLines` (38)
- `turnViewFrom` (29)

**Calls:**
- `filter` (20)
- `WeakRef` (8)

### `Date`
`[native code]` | Self: 0.1% (38.6ms) | Total: 0.1% (38.6ms) | Samples: 35

**Called by:**
- `hasTimestamp` (34)
- `shapedTurn` (1)

### `notedLiveShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3670` | Self: 0.1% (38.5ms) | Total: 5.3% (1.05s) | Samples: 35

**Called by:**
- `shapedTurn` (946)

**Calls:**
- `liveTurn` (641)
- `shapeTurn` (38)
- `shapeTurn` (25)
- `shapeTurn` (14)
- `shapeTurn` (14)
- `shapeTurn` (12)
- `(anonymous)` (12)
- `shapeTurn` (12)
- `shapeTurn` (10)
- `shapeTurn` (10)
- `shapeTurn` (9)
- `shapeTurn` (8)
- `withRetry` (8)
- `shapeTurn` (7)
- `shapeTurn` (6)
- `shapeTurn` (5)
- `shapeTurn` (5)
- `shapeTurn` (5)
- `shapeTurn` (4)
- `shapeTurn` (4)
- `shapeTurn` (4)
- `shapeTurn` (4)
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
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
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
- `liveTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)

### `hasTimestamp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts:20` | Self: 0.1% (36.4ms) | Total: 0.3% (74.7ms) | Samples: 33

**Called by:**
- `dated` (42)
- `showsTimestamp` (17)
- `showsTimestamp` (5)
- `turnClock` (3)
- `note` (1)

**Calls:**
- `Date` (34)
- `getTime` (1)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts:38` | Self: 0.1% (35.9ms) | Total: 0.1% (35.9ms) | Samples: 33

**Called by:**
- `member` (31)
- `shapedTurn` (2)

### `assign`
`[native code]` | Self: 0.1% (35.8ms) | Total: 0.1% (35.8ms) | Samples: 33

**Called by:**
- `codexLiveTurn` (28)
- `codexLiveTurn` (5)

### `turnArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1375` | Self: 0.1% (34.0ms) | Total: 0.4% (80.4ms) | Samples: 30

**Called by:**
- `turnViewFrom` (71)

**Calls:**
- `turnFoldStyle` (34)
- `turnFoldStyle` (4)
- `turnFoldStyle` (2)
- `turnFoldStyle` (1)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:298` | Self: 0.1% (33.9ms) | Total: 0.1% (33.9ms) | Samples: 30

**Called by:**
- `reduceEvent` (28)
- `reduceEvent` (2)

### `readWord`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:586` | Self: 0.1% (33.7ms) | Total: 0.1% (33.7ms) | Samples: 31

**Called by:**
- `lex` (31)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:726` | Self: 0.1% (32.6ms) | Total: 0.9% (190.7ms) | Samples: 29

**Called by:**
- `advance` (173)

**Calls:**
- `slice` (144)

### `note`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowUpdates.ts:19` | Self: 0.1% (32.5ms) | Total: 0.1% (32.5ms) | Samples: 29

**Called by:**
- `set` (29)

### `runParts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts:50` | Self: 0.1% (32.0ms) | Total: 0.1% (32.0ms) | Samples: 29

**Called by:**
- `cutLongRuns` (29)

### `sameShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1631` | Self: 0.1% (31.9ms) | Total: 0.1% (31.9ms) | Samples: 29

**Called by:**
- `sameShape` (21)
- `steadyRows` (8)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11998` | Self: 0.1% (31.3ms) | Total: 0.1% (34.5ms) | Samples: 28

**Called by:**
- `emit` (31)

**Calls:**
- `copyDataProperties` (3)

### `with`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts` | Self: 0.1% (30.8ms) | Total: 0.1% (30.8ms) | Samples: 28

**Called by:**
- `nextSeq` (28)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1549` | Self: 0.1% (30.1ms) | Total: 0.1% (30.1ms) | Samples: 27

**Called by:**
- `turnViewFrom` (27)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4350` | Self: 0.1% (30.0ms) | Total: 0.1% (38.3ms) | Samples: 27

**Called by:**
- `advance` (34)

**Calls:**
- `LINE` (7)

### `statusEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.1% (30.0ms) | Total: 0.1% (30.0ms) | Samples: 27

**Called by:**
- `rowEdge` (27)

### `findIndex`
`[native code]` | Self: 0.1% (29.2ms) | Total: 0.2% (52.9ms) | Samples: 27

**Called by:**
- `turnViewFrom` (12)
- `shapeTurn` (11)
- `turnClock` (9)
- `reduceEvent` (7)
- `shapedTurn` (3)
- `sinceAboveWorked` (3)
- `fold` (2)
- `lateSteersLast` (1)

**Calls:**
- `(anonymous)` (12)
- `(anonymous)` (3)
- `(anonymous)` (2)
- `(anonymous)` (2)
- `(anonymous)` (1)
- `(anonymous)` (1)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:97` | Self: 0.1% (28.7ms) | Total: 0.1% (28.7ms) | Samples: 26

**Called by:**
- `foldBackgroundRuns` (25)
- `shapeTurn` (1)

### `parse`
`[native code]` | Self: 0.1% (27.9ms) | Total: 0.1% (27.9ms) | Samples: 25

**Called by:**
- `parseJSON` (25)

### `steadyRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1606` | Self: 0.1% (27.9ms) | Total: 0.1% (27.9ms) | Samples: 26

**Called by:**
- `shapedTurn` (26)

### `isVisiblyEmptyText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:10` | Self: 0.1% (27.7ms) | Total: 0.1% (27.7ms) | Samples: 25

**Called by:**
- `isBareAgentText` (9)
- `isVisiblyEmptyMessage` (8)
- `isReply` (7)
- `hasMessage` (1)

### `noteKeptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:47` | Self: 0.1% (27.4ms) | Total: 0.1% (27.4ms) | Samples: 24

**Called by:**
- `sorted` (24)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts` | Self: 0.1% (26.2ms) | Total: 0.1% (26.2ms) | Samples: 24

**Called by:**
- `shapedTurn` (24)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2360` | Self: 0.1% (25.8ms) | Total: 0.1% (25.8ms) | Samples: 22

**Called by:**
- `shapedTurn` (22)

### `cloneObject`
`[native code]` | Self: 0.1% (24.8ms) | Total: 0.1% (24.8ms) | Samples: 22

**Called by:**
- `appendThought` (7)
- `liveFoldHidesWork` (6)
- `shapeTurn` (3)
- `provenanceNotice` (1)
- `(anonymous)` (1)
- `promptOf` (1)
- `endAssistantSegment` (1)
- `reduceLiveState` (1)
- `reduceEvent` (1)

### `readWord`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:530` | Self: 0.1% (24.7ms) | Total: 0.1% (24.7ms) | Samples: 22

**Called by:**
- `lex` (22)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11951` | Self: 0.1% (24.5ms) | Total: 0.1% (27.8ms) | Samples: 22

**Called by:**
- `emit` (25)

**Calls:**
- `copyDataProperties` (3)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:311` | Self: 0.1% (24.1ms) | Total: 0.1% (24.1ms) | Samples: 22

**Called by:**
- `(module)` (22)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11912` | Self: 0.1% (24.1ms) | Total: 0.1% (24.1ms) | Samples: 21

**Called by:**
- `emit` (21)

### `rowGridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2016` | Self: 0.1% (22.6ms) | Total: 0.1% (22.6ms) | Samples: 21

**Called by:**
- `gridMark` (21)

### `gridScale`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:119` | Self: 0.1% (22.6ms) | Total: 0.1% (22.6ms) | Samples: 21

**Called by:**
- `layoutConversation` (21)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1460` | Self: 0.1% (22.2ms) | Total: 0.2% (42.4ms) | Samples: 20

**Called by:**
- `turnViewFrom` (39)

**Calls:**
- `isVisiblyEmptyMessage` (11)
- `isVisiblyEmptyMessage` (3)
- `isVisiblyEmptyMessage` (3)
- `isVisiblyEmptyMessage` (1)
- `isVisiblyEmptyMessage` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4429` | Self: 0.1% (22.0ms) | Total: 0.1% (29.9ms) | Samples: 21

**Called by:**
- `advance` (28)

**Calls:**
- `tailGap` (6)
- `tailGap` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11992` | Self: 0.1% (21.4ms) | Total: 0.1% (21.4ms) | Samples: 20

**Called by:**
- `emit` (20)

### `sort`
`[native code]` | Self: 0.1% (21.3ms) | Total: 0.1% (25.7ms) | Samples: 19

**Called by:**
- `liveClock` (17)
- `createSimulation` (4)
- `replay` (2)

**Calls:**
- `(anonymous)` (2)
- `(anonymous)` (1)
- `(anonymous)` (1)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` | Self: 0.1% (21.3ms) | Total: 0.1% (21.3ms) | Samples: 20

**Called by:**
- `withSubagentLines` (14)
- `turnViewFrom` (6)

### `chunked`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:44` | Self: 0.1% (21.0ms) | Total: 0.1% (21.0ms) | Samples: 19

**Called by:**
- `say` (15)
- `think` (4)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:177` | Self: 0.1% (20.9ms) | Total: 0.1% (20.9ms) | Samples: 20

**Called by:**
- `withSubagentLines` (11)
- `turnViewFrom` (9)

### `shellCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:8` | Self: 0.1% (20.6ms) | Total: 0.1% (24.6ms) | Samples: 18

**Called by:**
- `pullRequestSourceCommand` (22)

**Calls:**
- `/&&\|\\|\\|\|\$\(\|[;\n&\|()]\|(?:(?:\\[^\s]\|(?!\$\()[^\s;&\|()]))+/g` (4)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:499` | Self: 0.1% (20.2ms) | Total: 0.1% (20.2ms) | Samples: 18

**Called by:**
- `find` (18)

### `pullRequestRowKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` | Self: 0.1% (20.0ms) | Total: 0.1% (20.0ms) | Samples: 18

**Called by:**
- `set` (18)

### `map`
`[native code]` | Self: 0.1% (19.8ms) | Total: 0.2% (40.5ms) | Samples: 18

**Called by:**
- `retainVisibleReplies` (17)
- `foldSegments` (11)
- `shapeTurn` (4)
- `createSimulation` (3)
- `textFromContent` (2)

**Calls:**
- `(anonymous)` (5)
- `(anonymous)` (4)
- `(anonymous)` (3)
- `(anonymous)` (3)
- `(anonymous)` (2)
- `(anonymous)` (1)
- `(anonymous)` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4323` | Self: 0.0% (19.7ms) | Total: 0.6% (120.8ms) | Samples: 18

**Called by:**
- `advance` (106)

**Calls:**
- `rowEdge` (79)
- `rowEdge` (7)
- `rowEdge` (2)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (19.6ms) | Total: 0.0% (19.6ms) | Samples: 18

**Called by:**
- `codexLiveTurn` (18)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4413` | Self: 0.0% (19.5ms) | Total: 0.2% (47.1ms) | Samples: 17

**Called by:**
- `advance` (43)

**Calls:**
- `transcriptGap` (6)
- `transcriptGap` (5)
- `gridLength` (5)
- `transcriptGap` (5)
- `workedHeadGap` (1)
- `transcriptGap` (1)
- `workedHeadGap` (1)
- `transcriptGap` (1)
- `transcriptGap` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4312` | Self: 0.0% (19.5ms) | Total: 0.1% (30.6ms) | Samples: 18

**Called by:**
- `advance` (28)

**Calls:**
- `visit` (10)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:517` | Self: 0.0% (19.4ms) | Total: 0.1% (21.5ms) | Samples: 18

**Called by:**
- `turnViewFrom` (20)

**Calls:**
- `(unknown)` (1)
- `delete` (1)

### `gridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1904` | Self: 0.0% (19.4ms) | Total: 0.2% (41.3ms) | Samples: 18

**Called by:**
- `layoutConversation` (39)

**Calls:**
- `headsIncomingTurn` (13)
- `headsIncomingTurn` (3)
- `headsIncomingTurn` (2)
- `headsIncomingTurn` (2)
- `headsIncomingTurn` (1)

### `turnHeaderId`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4170` | Self: 0.0% (19.3ms) | Total: 0.0% (19.3ms) | Samples: 17

**Called by:**
- `shapeLiveRows` (15)
- `(anonymous)` (2)

### `noteNotRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:128` | Self: 0.0% (19.1ms) | Total: 0.0% (19.1ms) | Samples: 17

**Called by:**
- `reduceRun` (17)

### `sameShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1645` | Self: 0.0% (19.0ms) | Total: 0.0% (19.0ms) | Samples: 17

**Called by:**
- `steadyRows` (15)
- `sameShape` (1)
- `steadyRows` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3957` | Self: 0.0% (19.0ms) | Total: 0.1% (20.1ms) | Samples: 17

**Called by:**
- `shapeLiveTurn` (18)

**Calls:**
- `isVisiblyEmptyMessage` (1)

### `putOrder`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:48` | Self: 0.0% (18.9ms) | Total: 0.1% (19.9ms) | Samples: 17

**Called by:**
- `set` (18)

**Calls:**
- `pullRequestRowKey` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3787` | Self: 0.0% (18.8ms) | Total: 0.2% (47.8ms) | Samples: 17

**Called by:**
- `filter` (43)

**Calls:**
- `hidesEveryCall` (18)
- `isVisiblyEmptyMessage` (5)
- `isVisiblyEmptyMessage` (3)

### `pageShown`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:18140` | Self: 0.0% (18.8ms) | Total: 0.0% (18.8ms) | Samples: 17

**Called by:**
- `emit` (17)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4294` | Self: 0.0% (18.7ms) | Total: 0.1% (19.9ms) | Samples: 16

**Called by:**
- `shapeLiveRows` (17)

**Calls:**
- `isButtonFooter` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (18.7ms) | Total: 0.0% (18.7ms) | Samples: 17

**Called by:**
- `filter` (5)
- `some` (5)
- `forEach` (4)
- `findIndex` (1)
- `AcpmuxDirectClient` (1)
- `find` (1)

### `noteKeptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:48` | Self: 0.0% (18.7ms) | Total: 0.0% (18.7ms) | Samples: 16

**Called by:**
- `sorted` (13)
- `turnViewFrom` (3)

### `namedIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:879` | Self: 0.0% (18.5ms) | Total: 0.0% (18.5ms) | Samples: 16

**Called by:**
- `reduce` (16)

### `stringify`
`[native code]` | Self: 0.0% (18.2ms) | Total: 0.0% (18.2ms) | Samples: 16

**Called by:**
- `mergeToolItem` (16)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2295` | Self: 0.0% (18.1ms) | Total: 0.2% (54.9ms) | Samples: 17

**Called by:**
- `shapedTurn` (50)

**Calls:**
- `steeredLiveTurn` (29)
- `steeredLiveTurn` (4)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:257` | Self: 0.0% (17.6ms) | Total: 0.0% (17.6ms) | Samples: 16

**Called by:**
- `(anonymous)` (9)
- `shapedTurn` (7)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9917` | Self: 0.0% (17.6ms) | Total: 0.0% (17.6ms) | Samples: 16

**Called by:**
- `reduce` (16)

### `flatIntoArrayWithCallback`
`[native code]` | Self: 0.0% (17.6ms) | Total: 0.6% (124.4ms) | Samples: 16

**Called by:**
- `flatMap` (85)
- `earlierRun` (7)
- `shapeTurn` (6)
- `shownAgentNames` (5)
- `flatIntoArrayWithCallback` (5)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (1)

**Calls:**
- `(anonymous)` (19)
- `(anonymous)` (17)
- `(anonymous)` (14)
- `withoutDrafts` (9)
- `(anonymous)` (9)
- `(anonymous)` (8)
- `(anonymous)` (5)
- `flatIntoArrayWithCallback` (5)
- `withoutDrafts` (2)
- `(anonymous)` (2)
- `(anonymous)` (2)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10783` | Self: 0.0% (17.5ms) | Total: 0.1% (33.5ms) | Samples: 16

**Called by:**
- `reduce` (31)

**Calls:**
- `textFromContent` (10)
- `textFromContent` (5)

### `replyFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:316` | Self: 0.0% (17.2ms) | Total: 0.0% (18.2ms) | Samples: 16

**Called by:**
- `pullRequestRowKey` (17)

**Calls:**
- `includes` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3652` | Self: 0.0% (17.2ms) | Total: 0.9% (192.7ms) | Samples: 16

**Called by:**
- `notedLiveShape` (175)

**Calls:**
- `foldMessageRuns` (43)
- `foldBackgroundRuns` (40)
- `foldMessageRuns` (39)
- `cutLongRuns` (12)
- `foldMessageRuns` (9)
- `foldBackgroundRuns` (6)
- `foldMessageRuns` (3)
- `foldMessageRuns` (2)
- `foldMessageRuns` (2)
- `foldMessageRuns` (1)
- `foldMessageRuns` (1)
- `foldBackgroundRuns` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4315` | Self: 0.0% (17.1ms) | Total: 0.0% (17.1ms) | Samples: 16

**Called by:**
- `advance` (16)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9884` | Self: 0.0% (17.1ms) | Total: 0.0% (17.1ms) | Samples: 16

**Called by:**
- `seekReplay` (16)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:955` | Self: 0.0% (17.0ms) | Total: 0.0% (17.0ms) | Samples: 15

**Called by:**
- `advance` (15)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:334` | Self: 0.0% (17.0ms) | Total: 0.0% (17.0ms) | Samples: 15

**Called by:**
- `reduceEvent` (6)
- `reduceEvent` (4)
- `reduceEvent` (2)
- `reduceEvent` (1)
- `endAssistantSegment` (1)
- `reduceEvent` (1)

### `storedOverrides`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:76` | Self: 0.0% (16.9ms) | Total: 0.0% (16.9ms) | Samples: 15

**Called by:**
- `experimentArm` (15)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12007` | Self: 0.0% (16.9ms) | Total: 0.0% (19.0ms) | Samples: 15

**Called by:**
- `emit` (17)

**Calls:**
- `copyDataProperties` (2)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` | Self: 0.0% (16.4ms) | Total: 0.0% (16.4ms) | Samples: 15

**Called by:**
- `set` (15)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11965` | Self: 0.0% (16.3ms) | Total: 0.0% (18.8ms) | Samples: 14

**Called by:**
- `emit` (16)

**Calls:**
- `copyDataProperties` (2)

### `sameShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1644` | Self: 0.0% (16.3ms) | Total: 0.0% (16.3ms) | Samples: 15

**Called by:**
- `steadyRows` (15)

### `update`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:37` | Self: 0.0% (16.2ms) | Total: 0.1% (27.2ms) | Samples: 12

**Called by:**
- `toolEnd` (7)
- `tool` (6)
- `(anonymous)` (4)
- `(anonymous)` (3)
- `background` (2)

**Calls:**
- `copyDataProperties` (10)

### `rowMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:230` | Self: 0.0% (16.0ms) | Total: 0.0% (16.0ms) | Samples: 15

**Called by:**
- `gridMark` (14)
- `noticeUnderFooter` (1)

### `activityFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:414` | Self: 0.0% (15.7ms) | Total: 0.0% (15.7ms) | Samples: 14

**Called by:**
- `rowFindings` (13)
- `rowFindings` (1)

### `reduceRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` | Self: 0.0% (15.6ms) | Total: 0.0% (15.6ms) | Samples: 14

**Called by:**
- `reduce` (14)

### `noteKeptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:42` | Self: 0.0% (15.6ms) | Total: 0.0% (15.6ms) | Samples: 14

**Called by:**
- `sorted` (8)
- `turnViewFrom` (6)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:299` | Self: 0.0% (15.5ms) | Total: 0.0% (15.5ms) | Samples: 14

**Called by:**
- `reduceEvent` (13)
- `reduceEvent` (1)

### `isVisiblyEmptyMessage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:31` | Self: 0.0% (15.3ms) | Total: 0.0% (15.3ms) | Samples: 14

**Called by:**
- `retainVisibleReplies` (4)
- `shapedTurn` (3)
- `answeringPerson` (3)
- `ownSteerIn` (2)
- `withoutDrafts` (1)
- `shapedTurn` (1)

### `isVisiblyEmptyMessage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` | Self: 0.0% (15.0ms) | Total: 0.0% (15.0ms) | Samples: 13

**Called by:**
- `(anonymous)` (3)
- `shapedTurn` (3)
- `ownSteerIn` (3)
- `retainVisibleReplies` (2)
- `answeringPerson` (1)
- `shapedTurn` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11945` | Self: 0.0% (15.0ms) | Total: 0.0% (17.2ms) | Samples: 13

**Called by:**
- `emit` (15)

**Calls:**
- `copyDataProperties` (2)

### `steadyRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1608` | Self: 0.0% (14.9ms) | Total: 0.6% (127.4ms) | Samples: 13

**Called by:**
- `shapedTurn` (114)

**Calls:**
- `sameShape` (60)
- `sameShape` (15)
- `sameShape` (15)
- `sameShape` (8)
- `sameShape` (2)
- `sameShape` (1)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:363` | Self: 0.0% (14.9ms) | Total: 0.0% (14.9ms) | Samples: 14

**Called by:**
- `set` (14)

### `settingArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/hostSettings.ts:62` | Self: 0.0% (14.8ms) | Total: 0.0% (14.8ms) | Samples: 13

**Called by:**
- `experimentArm` (13)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1511` | Self: 0.0% (14.6ms) | Total: 0.2% (43.5ms) | Samples: 13

**Called by:**
- `turnViewFrom` (39)

**Calls:**
- `supersededFooters` (12)
- `supersededFooters` (8)
- `sinceAboveWorked` (4)
- `supersededFooters` (1)
- `supersededFooters` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11989` | Self: 0.0% (14.4ms) | Total: 0.0% (18.8ms) | Samples: 13

**Called by:**
- `emit` (17)

**Calls:**
- `copyDataProperties` (4)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11955` | Self: 0.0% (14.2ms) | Total: 0.0% (18.8ms) | Samples: 13

**Called by:**
- `emit` (17)

**Calls:**
- `copyDataProperties` (2)
- `tailMidTurnShown` (1)
- `tailMidTurnShown` (1)

### `steadyRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1610` | Self: 0.0% (14.2ms) | Total: 0.0% (15.1ms) | Samples: 13

**Called by:**
- `shapedTurn` (14)

**Calls:**
- `sameShape` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10992` | Self: 0.0% (14.2ms) | Total: 0.0% (14.2ms) | Samples: 13

**Called by:**
- `reduce` (13)

### `prefixFlatMap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:132` | Self: 0.0% (13.7ms) | Total: 0.0% (17.2ms) | Samples: 12

**Called by:**
- `read` (15)

**Calls:**
- `keptPrefix` (1)
- `keptPrefix` (1)
- `keptPrefix` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11947` | Self: 0.0% (13.6ms) | Total: 0.0% (13.6ms) | Samples: 12

**Called by:**
- `emit` (12)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:343` | Self: 0.0% (13.5ms) | Total: 0.0% (13.5ms) | Samples: 12

**Called by:**
- `set` (12)

### `markAgentProgressSource`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:106` | Self: 0.0% (13.4ms) | Total: 0.0% (13.4ms) | Samples: 12

**Called by:**
- `emitNow` (12)

### `flatMap`
`[native code]` | Self: 0.0% (13.3ms) | Total: 0.5% (106.5ms) | Samples: 12

**Called by:**
- `outside` (28)
- `shapeTurn` (19)
- `renderRows` (17)
- `(anonymous)` (13)
- `shapeTurn` (8)
- `shownAgentNames` (6)
- `shapeTurn` (5)
- `earlierRun` (1)

**Calls:**
- `flatIntoArrayWithCallback` (85)

### `headsIncomingTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1935` | Self: 0.0% (13.3ms) | Total: 0.0% (13.3ms) | Samples: 13

**Called by:**
- `gridMark` (13)

### `supersededFooters`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3480` | Self: 0.0% (13.2ms) | Total: 0.0% (13.2ms) | Samples: 12

**Called by:**
- `shapedTurn` (12)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3641` | Self: 0.0% (13.2ms) | Total: 0.0% (13.2ms) | Samples: 12

**Called by:**
- `notedLiveShape` (12)

### `liveLineFrame`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:123` | Self: 0.0% (13.2ms) | Total: 0.0% (13.2ms) | Samples: 12

**Called by:**
- `codexLiveTurn` (12)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4583` | Self: 0.0% (13.1ms) | Total: 0.1% (37.2ms) | Samples: 12

**Called by:**
- `codexLiveTurn` (31)
- `codexLiveTurn` (2)

**Calls:**
- `sort` (17)
- `filter` (4)

### `publishRowSeq`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:104` | Self: 0.0% (13.1ms) | Total: 0.0% (13.1ms) | Samples: 12

**Called by:**
- `sorted` (12)

### `with`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:52` | Self: 0.0% (13.1ms) | Total: 0.0% (13.1ms) | Samples: 12

**Called by:**
- `nextSeq` (12)

### `withTail`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:67` | Self: 0.0% (12.9ms) | Total: 0.0% (12.9ms) | Samples: 12

**Called by:**
- `nextSeq` (12)

### `agentKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/agentKey.ts:4` | Self: 0.0% (12.9ms) | Total: 0.3% (76.4ms) | Samples: 11

**Called by:**
- `turnFoldStyle` (67)

**Calls:**
- `find` (56)

### `activityFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` | Self: 0.0% (12.5ms) | Total: 0.0% (12.5ms) | Samples: 11

**Called by:**
- `rowFindings` (11)

### `withTail`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts` | Self: 0.0% (12.4ms) | Total: 0.0% (12.4ms) | Samples: 11

**Called by:**
- `nextSeq` (11)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:165` | Self: 0.0% (12.4ms) | Total: 0.0% (12.4ms) | Samples: 11

**Called by:**
- `(anonymous)` (6)
- `shapedTurn` (5)

### `noteKeptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:46` | Self: 0.0% (12.3ms) | Total: 0.0% (13.3ms) | Samples: 11

**Called by:**
- `sorted` (12)

**Calls:**
- `delete` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4885` | Self: 0.0% (12.3ms) | Total: 0.1% (20.2ms) | Samples: 11

**Called by:**
- `some` (18)

**Calls:**
- `keepsOwnRow` (4)
- `awaitsPermission` (3)

### `matchAll`
`[native code]` | Self: 0.0% (12.2ms) | Total: 0.0% (12.2ms) | Samples: 11

**Called by:**
- `toolFindings` (8)
- `toolFindings` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:703` | Self: 0.0% (12.2ms) | Total: 0.1% (27.4ms) | Samples: 10

**Called by:**
- `advance` (23)

**Calls:**
- `firstDateUnchanged` (12)
- `firstDateUnchanged` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11183` | Self: 0.0% (12.2ms) | Total: 0.0% (12.2ms) | Samples: 11

**Called by:**
- `forEach` (11)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4325` | Self: 0.0% (12.1ms) | Total: 0.0% (12.1ms) | Samples: 11

**Called by:**
- `shapeLiveRows` (11)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3900` | Self: 0.0% (12.1ms) | Total: 0.0% (12.1ms) | Samples: 11

**Called by:**
- `shapeLiveTurn` (11)

### `isPullRequestCommand`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:144` | Self: 0.0% (12.0ms) | Total: 0.0% (13.1ms) | Samples: 11

**Called by:**
- `(anonymous)` (12)

**Calls:**
- `/\s+/` (1)

### `(module)`
`/tmp/ptb6prof/bench-advance.ts:14` | Self: 0.0% (12.0ms) | Total: 0.0% (12.0ms) | Samples: 10

### `lex`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:517` | Self: 0.0% (11.9ms) | Total: 0.0% (13.1ms) | Samples: 11

**Called by:**
- `simpleCommands` (12)

**Calls:**
- `test` (1)

### `withSubagentLines`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:441` | Self: 0.0% (11.9ms) | Total: 0.0% (11.9ms) | Samples: 4

**Called by:**
- `advance` (4)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2290` | Self: 0.0% (11.8ms) | Total: 0.1% (24.0ms) | Samples: 10

**Called by:**
- `shapedTurn` (19)
- `notedLiveShape` (2)

**Calls:**
- `findIndex` (11)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4403` | Self: 0.0% (11.7ms) | Total: 0.8% (172.0ms) | Samples: 11

**Called by:**
- `shapeLiveRows` (156)

**Calls:**
- `liveClock` (31)
- `assign` (28)
- `liveClock` (21)
- `liveClock` (18)
- `liveClock` (12)
- `liveClock` (12)
- `liveClock` (9)
- `liveClock` (8)
- `liveClock` (4)
- `liveClock` (1)
- `liveClock` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9965` | Self: 0.0% (11.7ms) | Total: 1.2% (253.3ms) | Samples: 10

**Called by:**
- `reduce` (229)

**Calls:**
- `reduce` (194)
- `reduce` (7)
- `reduce` (5)
- `reduce` (4)
- `reduce` (3)
- `reduce` (2)
- `reduce` (2)
- `reduce` (1)
- `reduce` (1)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:309` | Self: 0.0% (11.5ms) | Total: 0.0% (11.5ms) | Samples: 11

**Called by:**
- `cachedToolFindings` (11)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts` | Self: 0.0% (11.5ms) | Total: 0.0% (11.5ms) | Samples: 10

**Called by:**
- `turnViewFrom` (7)
- `turnViewFrom` (2)
- `shapeTurn` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4245` | Self: 0.0% (11.2ms) | Total: 15.4% (3.05s) | Samples: 10

**Called by:**
- `advance` (2759)

**Calls:**
- `freshLayoutArrays` (853)
- `freshLayoutArrays` (639)
- `freshLayoutArrays` (575)
- `freshLayoutArrays` (575)
- `freshLayoutArrays` (105)
- `freshLayoutArrays` (2)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1544` | Self: 0.0% (11.1ms) | Total: 0.0% (11.1ms) | Samples: 10

**Called by:**
- `turnViewFrom` (10)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11922` | Self: 0.0% (11.1ms) | Total: 0.0% (17.8ms) | Samples: 10

**Called by:**
- `emit` (16)

**Calls:**
- `copyDataProperties` (6)

### `backgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (11.1ms) | Total: 0.0% (11.1ms) | Samples: 10

**Called by:**
- `markBackgroundCall` (10)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11966` | Self: 0.0% (11.1ms) | Total: 0.0% (13.4ms) | Samples: 10

**Called by:**
- `emit` (12)

**Calls:**
- `copyDataProperties` (2)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4435` | Self: 0.0% (11.0ms) | Total: 0.0% (15.7ms) | Samples: 10

**Called by:**
- `advance` (14)

**Calls:**
- `copyDataProperties` (4)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:601` | Self: 0.0% (11.0ms) | Total: 0.0% (11.0ms) | Samples: 9

**Called by:**
- `advance` (9)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2606` | Self: 0.0% (11.0ms) | Total: 0.0% (13.4ms) | Samples: 10

**Called by:**
- `notedLiveShape` (10)
- `shapedTurn` (2)

**Calls:**
- `filter` (2)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:300` | Self: 0.0% (11.0ms) | Total: 0.0% (11.0ms) | Samples: 10

**Called by:**
- `(module)` (10)

### `includes`
`[native code]` | Self: 0.0% (10.9ms) | Total: 0.0% (10.9ms) | Samples: 10

**Called by:**
- `emitNow` (5)
- `reduceEvent` (1)
- `list` (1)
- `list` (1)
- `replyFindings` (1)
- `isPullRequestCommand` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:210` | Self: 0.0% (10.7ms) | Total: 0.0% (11.9ms) | Samples: 10

**Called by:**
- `reduceEvent` (11)

**Calls:**
- `copyDataProperties` (1)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:504` | Self: 0.0% (10.7ms) | Total: 0.0% (18.2ms) | Samples: 10

**Called by:**
- `turnViewFrom` (17)

**Calls:**
- `some` (7)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11928` | Self: 0.0% (10.7ms) | Total: 0.0% (12.7ms) | Samples: 10

**Called by:**
- `emit` (12)

**Calls:**
- `copyDataProperties` (2)

### `textFromContent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` | Self: 0.0% (10.4ms) | Total: 0.0% (10.4ms) | Samples: 10

**Called by:**
- `reduceEvent` (10)

### `steeredLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4056` | Self: 0.0% (10.3ms) | Total: 0.1% (32.5ms) | Samples: 9

**Called by:**
- `shapeTurn` (29)

**Calls:**
- `turnFoldStyle` (19)
- `foldsInOrder` (1)

### `seekReplay`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (10.2ms) | Total: 0.0% (10.2ms) | Samples: 9

**Called by:**
- `advance` (9)

### `markOneRowChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:31` | Self: 0.0% (10.2ms) | Total: 0.0% (15.6ms) | Samples: 10

**Called by:**
- `sorted` (15)

**Calls:**
- `serialOf` (4)
- `serialOf` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11976` | Self: 0.0% (10.1ms) | Total: 0.0% (12.2ms) | Samples: 9

**Called by:**
- `emit` (11)

**Calls:**
- `copyDataProperties` (2)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:187` | Self: 0.0% (10.1ms) | Total: 0.0% (14.3ms) | Samples: 9

**Called by:**
- `withSubagentLines` (7)
- `turnViewFrom` (6)

**Calls:**
- `deref` (4)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4877` | Self: 0.0% (10.1ms) | Total: 0.1% (31.7ms) | Samples: 9

**Called by:**
- `shapeLiveRows` (28)

**Calls:**
- `shows` (13)
- `cloneObject` (6)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4569` | Self: 0.0% (10.0ms) | Total: 0.0% (15.5ms) | Samples: 9

**Called by:**
- `codexLiveTurn` (12)
- `codexLiveTurn` (2)

**Calls:**
- `every` (3)
- `think` (2)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4209` | Self: 0.0% (10.0ms) | Total: 0.2% (58.0ms) | Samples: 10

**Called by:**
- `advance` (53)

**Calls:**
- `rowEdge` (30)
- `nextDrawnRow` (11)
- `rowEdge` (1)
- `rowEdge` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:948` | Self: 0.0% (10.0ms) | Total: 0.0% (18.1ms) | Samples: 9

**Called by:**
- `advance` (16)

**Calls:**
- `some` (7)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:975` | Self: 0.0% (10.0ms) | Total: 0.0% (11.0ms) | Samples: 9

**Called by:**
- `advance` (10)

**Calls:**
- `markRecovered` (1)

### `sameIds`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:483` | Self: 0.0% (9.8ms) | Total: 0.0% (9.8ms) | Samples: 9

**Called by:**
- `turnViewFrom` (9)

### `get`
`[native code]` | Self: 0.0% (9.7ms) | Total: 0.0% (9.7ms) | Samples: 9

**Called by:**
- `mcpCall` (6)
- `advance` (1)
- `reduceEvent` (1)
- `set` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10984` | Self: 0.0% (9.7ms) | Total: 0.0% (9.7ms) | Samples: 9

**Called by:**
- `reduce` (9)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:634` | Self: 0.0% (9.7ms) | Total: 0.0% (9.7ms) | Samples: 9

**Called by:**
- `advance` (9)

### `lineCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (9.7ms) | Total: 0.0% (9.7ms) | Samples: 9

**Called by:**
- `shapeLiveRows` (9)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4203` | Self: 0.0% (9.3ms) | Total: 0.0% (9.3ms) | Samples: 9

**Called by:**
- `advance` (9)

### `rowAirLook`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:37` | Self: 0.0% (9.3ms) | Total: 0.0% (9.3ms) | Samples: 9

**Called by:**
- `transcriptLineRow` (9)

### `compound`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:120` | Self: 0.0% (9.3ms) | Total: 0.0% (9.3ms) | Samples: 9

**Called by:**
- `list` (9)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4432` | Self: 0.0% (9.1ms) | Total: 0.1% (27.3ms) | Samples: 8

**Called by:**
- `advance` (24)

**Calls:**
- `copyDataProperties` (16)

### `markOneRowChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:30` | Self: 0.0% (9.0ms) | Total: 0.0% (9.0ms) | Samples: 8

**Called by:**
- `sorted` (8)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:331` | Self: 0.0% (9.0ms) | Total: 41.8% (8.28s) | Samples: 8

**Called by:**
- `(module)` (7464)

**Calls:**
- `turnViewFrom` (2186)
- `turnViewFrom` (1303)
- `turnViewFrom` (899)
- `turnViewFrom` (438)
- `turnViewFrom` (428)
- `turnViewFrom` (375)
- `turnViewFrom` (342)
- `turnViewFrom` (337)
- `turnViewFrom` (203)
- `turnViewFrom` (173)
- `turnViewFrom` (170)
- `turnViewFrom` (114)
- `turnViewFrom` (93)
- `turnViewFrom` (73)
- `turnViewFrom` (24)
- `turnViewFrom` (23)
- `turnViewFrom` (22)
- `turnViewFrom` (17)
- `turnViewFrom` (16)
- `turnViewFrom` (16)
- `turnViewFrom` (15)
- `turnViewFrom` (15)
- `turnViewFrom` (13)
- `turnViewFrom` (12)
- `turnViewFrom` (11)
- `turnViewFrom` (10)
- `turnViewFrom` (10)
- `turnViewFrom` (9)
- `turnViewFrom` (9)
- `turnViewFrom` (9)
- `turnViewFrom` (9)
- `turnViewFrom` (8)
- `turnViewFrom` (8)
- `turnViewFrom` (7)
- `turnViewFrom` (6)
- `turnViewFrom` (5)
- `turnViewFrom` (5)
- `turnViewFrom` (5)
- `turnViewFrom` (4)
- `turnViewFrom` (4)
- `turnViewFrom` (4)
- `turnViewFrom` (4)
- `turnViewFrom` (4)
- `turnViewFrom` (3)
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

### `shapeLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (9.0ms) | Total: 0.0% (9.0ms) | Samples: 8

**Called by:**
- `liveTurn` (8)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11943` | Self: 0.0% (8.9ms) | Total: 0.0% (10.9ms) | Samples: 8

**Called by:**
- `emit` (10)

**Calls:**
- `copyDataProperties` (2)

### `WeakRef`
`[native code]` | Self: 0.0% (8.9ms) | Total: 0.0% (8.9ms) | Samples: 8

**Called by:**
- `read` (8)

### `wallSpan`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:166` | Self: 0.0% (8.9ms) | Total: 0.0% (15.5ms) | Samples: 8

**Called by:**
- `turnClock` (14)

**Calls:**
- `spanTimes` (5)
- `spanTimes` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1458` | Self: 0.0% (8.8ms) | Total: 0.1% (24.1ms) | Samples: 8

**Called by:**
- `turnViewFrom` (22)

**Calls:**
- `filter` (14)

### `withoutDrafts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3580` | Self: 0.0% (8.8ms) | Total: 0.0% (13.3ms) | Samples: 8

**Called by:**
- `flatIntoArrayWithCallback` (9)
- `earlierRun` (3)

**Calls:**
- `isVisiblyEmptyMessage` (3)
- `isVisiblyEmptyMessage` (1)

### `add`
`[native code]` | Self: 0.0% (8.8ms) | Total: 0.0% (8.8ms) | Samples: 8

**Called by:**
- `retainVisibleReplies` (8)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:499` | Self: 0.0% (8.8ms) | Total: 0.0% (8.8ms) | Samples: 8

**Called by:**
- `turnViewFrom` (8)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11977` | Self: 0.0% (8.8ms) | Total: 0.0% (12.8ms) | Samples: 8

**Called by:**
- `emit` (12)

**Calls:**
- `copyDataProperties` (4)

### `hasMessage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:6` | Self: 0.0% (8.7ms) | Total: 0.0% (9.9ms) | Samples: 8

**Called by:**
- `visit` (9)

**Calls:**
- `isVisiblyEmptyText` (1)

### `finish`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:45` | Self: 0.0% (8.7ms) | Total: 0.0% (8.7ms) | Samples: 8

**Called by:**
- `layoutConversation` (8)

### `supersededFooters`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (8.7ms) | Total: 0.0% (8.7ms) | Samples: 8

**Called by:**
- `shapedTurn` (8)

### `get`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts` | Self: 0.0% (8.7ms) | Total: 0.0% (8.7ms) | Samples: 8

**Called by:**
- `member` (7)
- `shapedTurn` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11997` | Self: 0.0% (8.6ms) | Total: 0.0% (10.8ms) | Samples: 8

**Called by:**
- `emit` (10)

**Calls:**
- `copyDataProperties` (2)

### `staysOut`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (8.6ms) | Total: 0.0% (8.6ms) | Samples: 8

**Called by:**
- `out` (8)

### `/(?<![\w/.:#-])([\w-][\w.-]*)\/([\w.-]+)#(\d+)\b/g`
`[native code]` | Self: 0.0% (8.6ms) | Total: 0.0% (8.6ms) | Samples: 8

**Called by:**
- `toolFindings` (8)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12021` | Self: 0.0% (8.6ms) | Total: 0.0% (11.9ms) | Samples: 8

**Called by:**
- `emit` (11)

**Calls:**
- `copyDataProperties` (2)
- `promptCountAwaited` (1)

### `workKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3351` | Self: 0.0% (8.6ms) | Total: 0.0% (8.6ms) | Samples: 8

**Called by:**
- `shapeTurn` (8)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11887` | Self: 0.0% (8.5ms) | Total: 0.0% (8.5ms) | Samples: 8

**Called by:**
- `emit` (8)

### `markOneRowChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:32` | Self: 0.0% (8.5ms) | Total: 0.0% (8.5ms) | Samples: 8

**Called by:**
- `sorted` (8)

### `clearTimeout`
`[native code]` | Self: 0.0% (8.5ms) | Total: 0.0% (8.5ms) | Samples: 8

**Called by:**
- `emitNow` (8)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1536` | Self: 0.0% (8.5ms) | Total: 0.0% (8.5ms) | Samples: 7

**Called by:**
- `turnViewFrom` (7)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:842` | Self: 0.0% (8.4ms) | Total: 12.3% (2.43s) | Samples: 8

**Called by:**
- `advance` (2186)

**Calls:**
- `shapedTurn` (1601)
- `shapedTurn` (169)
- `shapedTurn` (43)
- `shapedTurn` (43)
- `shapedTurn` (39)
- `shapedTurn` (39)
- `shapedTurn` (39)
- `shapedTurn` (27)
- `shapedTurn` (25)
- `shapedTurn` (22)
- `shapedTurn` (22)
- `shapedTurn` (15)
- `shapedTurn` (13)
- `shapedTurn` (10)
- `shapedTurn` (10)
- `shapedTurn` (8)
- `shapedTurn` (7)
- `shapedTurn` (7)
- `shapedTurn` (6)
- `shapedTurn` (5)
- `shapedTurn` (4)
- `shapedTurn` (4)
- `shapedTurn` (3)
- `shapedTurn` (3)
- `shapedTurn` (3)
- `shapedTurn` (2)
- `shapedTurn` (2)
- `shapedTurn` (2)
- `shapedTurn` (1)
- `shapedTurn` (1)
- `shapedTurn` (1)
- `shapedTurn` (1)
- `shapedTurn` (1)

### `push`
`[native code]` | Self: 0.0% (8.3ms) | Total: 0.0% (8.3ms) | Samples: 8

**Called by:**
- `turnViewFrom` (5)
- `shapeTurn` (2)
- `shapeTurn` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10894` | Self: 0.0% (8.3ms) | Total: 0.0% (10.3ms) | Samples: 8

**Called by:**
- `reduce` (10)

**Calls:**
- `copyDataProperties` (2)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:167` | Self: 0.0% (8.2ms) | Total: 0.1% (22.4ms) | Samples: 7

**Called by:**
- `reduceEvent` (20)

**Calls:**
- `toolDiffs` (6)
- `toolDiffs` (4)
- `toolDiffs` (2)
- `toolDiffs` (1)

### `LINE`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` | Self: 0.0% (8.2ms) | Total: 0.0% (8.2ms) | Samples: 7

**Called by:**
- `layoutConversation` (7)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9901` | Self: 0.0% (8.1ms) | Total: 0.0% (8.1ms) | Samples: 7

**Called by:**
- `reduce` (7)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:387` | Self: 0.0% (8.1ms) | Total: 0.0% (11.3ms) | Samples: 7

**Called by:**
- `runIn` (10)

**Calls:**
- `/^[A-Za-z_]\w*\+?=$/` (3)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2792` | Self: 0.0% (8.1ms) | Total: 0.2% (43.8ms) | Samples: 7

**Called by:**
- `shapedTurn` (26)
- `notedLiveShape` (14)

**Calls:**
- `outside` (27)
- `flatIntoArrayWithCallback` (6)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:603` | Self: 0.0% (8.0ms) | Total: 0.0% (8.0ms) | Samples: 7

**Called by:**
- `advance` (7)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:205` | Self: 0.0% (8.0ms) | Total: 0.0% (9.2ms) | Samples: 7

**Called by:**
- `reduceEvent` (8)

**Calls:**
- `copyDataProperties` (1)

### `statusEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2801` | Self: 0.0% (8.0ms) | Total: 0.0% (8.0ms) | Samples: 7

**Called by:**
- `rowEdge` (7)

### `steadyRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1619` | Self: 0.0% (7.9ms) | Total: 0.0% (7.9ms) | Samples: 7

**Called by:**
- `shapedTurn` (7)

### `callText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:127` | Self: 0.0% (7.7ms) | Total: 0.0% (7.7ms) | Samples: 7

**Called by:**
- `pullRequestSourceCommand` (7)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:867` | Self: 0.0% (7.7ms) | Total: 0.0% (10.0ms) | Samples: 7

**Called by:**
- `advance` (9)

**Calls:**
- `hiddenInBackground` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11973` | Self: 0.0% (7.7ms) | Total: 0.0% (7.7ms) | Samples: 7

**Called by:**
- `emit` (7)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1404` | Self: 0.0% (7.7ms) | Total: 0.0% (8.8ms) | Samples: 7

**Called by:**
- `turnViewFrom` (8)

**Calls:**
- `openMessageRuns` (1)

### `liveGapLook`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:75` | Self: 0.0% (7.7ms) | Total: 0.0% (7.7ms) | Samples: 7

**Called by:**
- `tailGap` (5)
- `liveStepGap` (2)

### `isWorkNarration`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5008` | Self: 0.0% (7.7ms) | Total: 0.0% (10.1ms) | Samples: 7

**Called by:**
- `isTakeaway` (9)

**Calls:**
- `/[.!?](?:\s+\|$)/` (1)
- `split` (1)

### `forEach`
`[native code]` | Self: 0.0% (7.6ms) | Total: 0.2% (50.7ms) | Samples: 7

**Called by:**
- `backgroundCall` (21)
- `say` (11)
- `think` (9)
- `imagesFromContent` (1)

**Calls:**
- `(anonymous)` (11)
- `(anonymous)` (9)
- `(anonymous)` (4)
- `(anonymous)` (4)
- `(anonymous)` (3)
- `(anonymous)` (2)
- `(anonymous)` (1)
- `visit` (1)

### `markPullRequestActivityVersion`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:434` | Self: 0.0% (7.6ms) | Total: 0.0% (7.6ms) | Samples: 7

**Called by:**
- `sorted` (7)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:5` | Self: 0.0% (7.6ms) | Total: 0.0% (7.6ms) | Samples: 6

**Called by:**
- `find` (6)

### `renderCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/renderCall.ts:45` | Self: 0.0% (7.6ms) | Total: 0.0% (10.5ms) | Samples: 7

**Called by:**
- `(anonymous)` (8)
- `(anonymous)` (2)

**Calls:**
- `readCall` (3)

### `retryTargetAt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:351` | Self: 0.0% (7.5ms) | Total: 0.0% (12.8ms) | Samples: 7

**Called by:**
- `turnViewFrom` (12)

**Calls:**
- `isRetryablePrompt` (5)

### `callText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:129` | Self: 0.0% (7.5ms) | Total: 0.0% (8.5ms) | Samples: 7

**Called by:**
- `pullRequestSourceCommand` (8)

**Calls:**
- `/"(?:[^"\\]\|\\.)*"\|'[^']*'/g` (1)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:95` | Self: 0.0% (7.4ms) | Total: 0.0% (7.4ms) | Samples: 7

**Called by:**
- `turnViewFrom` (5)
- `shapeTurn` (1)
- `foldBackgroundRuns` (1)

### `clear`
`[native code]` | Self: 0.0% (7.3ms) | Total: 0.0% (7.3ms) | Samples: 7

**Called by:**
- `reduceEvent` (6)
- `takeChangedProgress` (1)

### `(module)`
`/tmp/ptb6prof/bench-advance.ts:12` | Self: 0.0% (7.3ms) | Total: 0.0% (7.3ms) | Samples: 7

### `every`
`[native code]` | Self: 0.0% (7.3ms) | Total: 0.1% (27.6ms) | Samples: 7

**Called by:**
- `compound` (8)
- `isWorkNarration` (8)
- `liveClock` (3)
- `turnViewFrom` (2)
- `isTakeaway` (2)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `onlyQuietThoughts` (1)

**Calls:**
- `(anonymous)` (6)
- `(anonymous)` (5)
- `(anonymous)` (2)
- `(anonymous)` (2)
- `isQuietThought` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `isThought` (1)

### `noteKeptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:40` | Self: 0.0% (7.2ms) | Total: 0.0% (7.2ms) | Samples: 7

**Called by:**
- `sorted` (6)
- `turnViewFrom` (1)

### `publish`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowUpdates.ts:22` | Self: 0.0% (7.1ms) | Total: 0.0% (7.1ms) | Samples: 7

**Called by:**
- `sorted` (7)

### `settleNextSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1166` | Self: 0.0% (7.0ms) | Total: 0.0% (7.0ms) | Samples: 6

**Called by:**
- `turnViewFrom` (6)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:909` | Self: 0.0% (7.0ms) | Total: 0.0% (7.0ms) | Samples: 6

**Called by:**
- `emitNow` (6)

### `emit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11618` | Self: 0.0% (7.0ms) | Total: 16.2% (3.22s) | Samples: 6

**Called by:**
- `seekReplay` (2912)

**Calls:**
- `emitNow` (2346)
- `emitNow` (31)
- `emitNow` (27)
- `emitNow` (25)
- `emitNow` (21)
- `emitNow` (20)
- `emitNow` (17)
- `emitNow` (17)
- `emitNow` (17)
- `emitNow` (17)
- `emitNow` (16)
- `emitNow` (16)
- `emitNow` (15)
- `emitNow` (14)
- `emitNow` (13)
- `emitNow` (12)
- `emitNow` (12)
- `emitNow` (12)
- `emitNow` (12)
- `emitNow` (12)
- `emitNow` (11)
- `emitNow` (11)
- `emitNow` (10)
- `emitNow` (10)
- `emitNow` (10)
- `emitNow` (10)
- `emitNow` (10)
- `emitNow` (9)
- `emitNow` (8)
- `emitNow` (7)
- `emitNow` (7)
- `emitNow` (7)
- `emitNow` (7)
- `emitNow` (7)
- `emitNow` (7)
- `emitNow` (7)
- `emitNow` (6)
- `emitNow` (6)
- `emitNow` (6)
- `emitNow` (6)
- `emitNow` (5)
- `emitNow` (5)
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

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3945` | Self: 0.0% (7.0ms) | Total: 1.7% (346.2ms) | Samples: 6

**Called by:**
- `shapeLiveTurn` (311)

**Calls:**
- `codexLiveTurn` (156)
- `shapeAs` (46)
- `codexLiveTurn` (17)
- `codexLiveTurn` (17)
- `codexLiveTurn` (15)
- `codexLiveTurn` (13)
- `codexLiveTurn` (11)
- `codexLiveTurn` (6)
- `codexLiveTurn` (5)
- `codexLiveTurn` (5)
- `codexLiveTurn` (4)
- `codexLiveTurn` (2)
- `codexLiveTurn` (2)
- `codexLiveTurn` (1)
- `codexLiveTurn` (1)
- `codexLiveTurn` (1)
- `codexLiveTurn` (1)
- `shapeAs` (1)
- `codexLiveTurn` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2270` | Self: 0.0% (7.0ms) | Total: 0.0% (7.0ms) | Samples: 6

**Called by:**
- `shapedTurn` (6)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts` | Self: 0.0% (6.9ms) | Total: 0.0% (6.9ms) | Samples: 7

**Called by:**
- `shapedTurn` (4)
- `(anonymous)` (3)

### `turnWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:140` | Self: 0.0% (6.9ms) | Total: 0.0% (10.4ms) | Samples: 6

**Called by:**
- `shapeTurn` (9)

**Calls:**
- `spanTimes` (3)

### `codexRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4938` | Self: 0.0% (6.8ms) | Total: 0.0% (6.8ms) | Samples: 6

**Called by:**
- `shapeAs` (6)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:508` | Self: 0.0% (6.8ms) | Total: 0.0% (6.8ms) | Samples: 6

**Called by:**
- `turnViewFrom` (6)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:801` | Self: 0.0% (6.8ms) | Total: 0.0% (18.6ms) | Samples: 6

**Called by:**
- `advance` (17)

**Calls:**
- `sameIds` (9)
- `every` (2)

### `isAnswer`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1781` | Self: 0.0% (6.7ms) | Total: 0.0% (6.7ms) | Samples: 6

**Called by:**
- `isReply` (5)
- `turnViewFrom` (1)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:201` | Self: 0.0% (6.7ms) | Total: 0.0% (6.7ms) | Samples: 6

**Called by:**
- `cachedToolFindings` (6)

### `foldSegments`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1947` | Self: 0.0% (6.7ms) | Total: 0.0% (6.7ms) | Samples: 6

**Called by:**
- `shapeTurn` (6)

### `withRetry`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3716` | Self: 0.0% (6.6ms) | Total: 0.0% (9.0ms) | Samples: 6

**Called by:**
- `notedLiveShape` (8)

**Calls:**
- `find` (2)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:319` | Self: 0.0% (6.6ms) | Total: 0.0% (6.6ms) | Samples: 6

**Called by:**
- `reduceEvent` (5)
- `endAssistantSegment` (1)

### `(unknown)`
`[native code]` | Self: 0.0% (6.6ms) | Total: 0.0% (6.6ms) | Samples: 6

**Called by:**
- `retainVisibleReplies` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4404` | Self: 0.0% (6.6ms) | Total: 0.0% (6.6ms) | Samples: 6

**Called by:**
- `shapeLiveRows` (6)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4423` | Self: 0.0% (6.6ms) | Total: 0.0% (6.6ms) | Samples: 6

**Called by:**
- `advance` (6)

### `toolDiffs`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:22` | Self: 0.0% (6.6ms) | Total: 0.0% (6.6ms) | Samples: 6

**Called by:**
- `mergeToolItem` (6)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:503` | Self: 0.0% (6.6ms) | Total: 0.1% (28.0ms) | Samples: 6

**Called by:**
- `turnViewFrom` (25)

**Calls:**
- `slice` (19)

### `isReply`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1870` | Self: 0.0% (6.5ms) | Total: 0.1% (22.1ms) | Samples: 6

**Called by:**
- `isFinalAnswer` (16)
- `steerDialogueIn` (3)
- `answerAt` (1)

**Calls:**
- `isVisiblyEmptyText` (7)
- `isAnswer` (5)
- `isAnswer` (1)
- `isVisiblyEmptyText` (1)

### `appendThought`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:318` | Self: 0.0% (6.5ms) | Total: 0.0% (9.6ms) | Samples: 6

**Called by:**
- `reduceEvent` (9)

**Calls:**
- `copyDataProperties` (3)

### `MessagePlacement`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts` | Self: 0.0% (6.5ms) | Total: 0.0% (6.5ms) | Samples: 6

**Called by:**
- `layoutConversation` (6)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10989` | Self: 0.0% (6.5ms) | Total: 0.0% (7.5ms) | Samples: 6

**Called by:**
- `reduce` (7)

**Calls:**
- `isPlumbingCall` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10943` | Self: 0.0% (6.5ms) | Total: 0.0% (6.5ms) | Samples: 6

**Called by:**
- `reduce` (6)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10060` | Self: 0.0% (6.5ms) | Total: 0.0% (6.5ms) | Samples: 6

**Called by:**
- `reduce` (6)

### `Map`
`[native code]` | Self: 0.0% (6.4ms) | Total: 0.0% (6.4ms) | Samples: 6

**Called by:**
- `createSimulation` (5)
- `settleNextSteps` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1457` | Self: 0.0% (6.4ms) | Total: 0.0% (14.7ms) | Samples: 6

**Called by:**
- `turnViewFrom` (13)

**Calls:**
- `lateSteersLast` (4)
- `lateSteersLast` (3)

### `isQuietThought`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts:28` | Self: 0.0% (6.4ms) | Total: 0.0% (6.4ms) | Samples: 6

**Called by:**
- `latestRunSteps` (4)
- `(anonymous)` (2)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:986` | Self: 0.0% (6.3ms) | Total: 0.0% (17.1ms) | Samples: 6

**Called by:**
- `advance` (16)

**Calls:**
- `noteKeptPrefix` (6)
- `noteKeptPrefix` (3)
- `noteKeptPrefix` (1)

### `compactPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4454` | Self: 0.0% (6.3ms) | Total: 0.0% (6.3ms) | Samples: 6

**Called by:**
- `headsOwnTurn` (5)
- `codexLiveTurn` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11872` | Self: 0.0% (6.3ms) | Total: 0.0% (14.8ms) | Samples: 6

**Called by:**
- `emit` (14)

**Calls:**
- `clearTimeout` (8)

### `drawsNothing`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2871` | Self: 0.0% (6.2ms) | Total: 0.0% (19.2ms) | Samples: 6

**Called by:**
- `nextDrawnRow` (13)
- `prevDrawnRow` (2)
- `layoutConversation` (1)
- `layoutConversation` (1)

**Calls:**
- `hidesEveryCall` (11)

### `codexRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4935` | Self: 0.0% (6.2ms) | Total: 0.0% (6.2ms) | Samples: 6

**Called by:**
- `shapeAs` (6)

### `workedHeadGapLook`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:261` | Self: 0.0% (6.2ms) | Total: 0.0% (6.2ms) | Samples: 6

**Called by:**
- `workedHeadGap` (6)

### `delete`
`[native code]` | Self: 0.0% (6.2ms) | Total: 0.0% (6.2ms) | Samples: 6

**Called by:**
- `retainVisibleReplies` (3)
- `noteKeptPrefix` (1)
- `promptRecorded` (1)
- `retainVisibleReplies` (1)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9893` | Self: 0.0% (6.2ms) | Total: 19.1% (3.79s) | Samples: 6

**Called by:**
- `seekReplay` (3439)

**Calls:**
- `reduceEvent` (1965)
- `reduceEvent` (229)
- `reduceEvent` (213)
- `reduceEvent` (102)
- `reduceEvent` (98)
- `reduceEvent` (69)
- `reduceEvent` (56)
- `reduceEvent` (49)
- `reduceEvent` (42)
- `reduceEvent` (31)
- `reduceEvent` (30)
- `reduceEvent` (26)
- `reduceEvent` (24)
- `reduceEvent` (19)
- `reduceEvent` (19)
- `reduceEvent` (18)
- `reduceEvent` (16)
- `reduceEvent` (15)
- `reduceEvent` (15)
- `reduceEvent` (13)
- `reduceEvent` (13)
- `reduceEvent` (12)
- `reduceEvent` (10)
- `reduceEvent` (9)
- `reduceEvent` (8)
- `reduceEvent` (8)
- `reduceEvent` (8)
- `reduceEvent` (8)
- `reduceEvent` (7)
- `reduceEvent` (7)
- `reduceEvent` (7)
- `reduceEvent` (7)
- `reduceEvent` (7)
- `reduceEvent` (7)
- `reduceEvent` (7)
- `reduceEvent` (7)
- `reduceEvent` (7)
- `reduceEvent` (6)
- `reduceEvent` (6)
- `reduceEvent` (6)
- `reduceEvent` (6)
- `reduceEvent` (6)
- `reduceEvent` (6)
- `reduceEvent` (6)
- `reduceEvent` (5)
- `reduceEvent` (5)
- `reduceEvent` (5)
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
- `reduceEvent` (4)
- `reduceEvent` (4)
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

### `liveWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (6.2ms) | Total: 0.0% (6.2ms) | Samples: 6

**Called by:**
- `shapeLiveTurn` (6)

### `noteChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:469` | Self: 0.0% (6.2ms) | Total: 0.0% (6.2ms) | Samples: 6

**Called by:**
- `set` (5)
- `delete` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10944` | Self: 0.0% (6.2ms) | Total: 0.0% (7.1ms) | Samples: 6

**Called by:**
- `reduce` (7)

**Calls:**
- `get` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2359` | Self: 0.0% (6.1ms) | Total: 0.1% (27.8ms) | Samples: 6

**Called by:**
- `shapedTurn` (25)

**Calls:**
- `turnFoldStyle` (13)
- `isAgentPrompt` (4)
- `isAgentPrompt` (1)
- `turnFoldStyle` (1)

### `isPullRequestCommand`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:149` | Self: 0.0% (6.1ms) | Total: 0.0% (7.1ms) | Samples: 5

**Called by:**
- `(anonymous)` (6)

**Calls:**
- `includes` (1)

### `ownsSlot`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:384` | Self: 0.0% (6.0ms) | Total: 0.0% (6.0ms) | Samples: 5

**Called by:**
- `keepOrdered` (5)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:303` | Self: 0.0% (6.0ms) | Total: 0.1% (23.6ms) | Samples: 5

**Called by:**
- `cachedToolFindings` (21)

**Calls:**
- `/(?<![\w/.:#-])([\w-][\w.-]*)\/([\w.-]+)#(\d+)\b/g` (8)
- `matchAll` (8)

### `rowMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:242` | Self: 0.0% (5.9ms) | Total: 0.0% (5.9ms) | Samples: 5

**Called by:**
- `gridMark` (5)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:510` | Self: 0.0% (5.9ms) | Total: 0.0% (5.9ms) | Samples: 5

**Called by:**
- `turnViewFrom` (5)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1011` | Self: 0.0% (5.9ms) | Total: 0.0% (5.9ms) | Samples: 5

**Called by:**
- `advance` (5)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:360` | Self: 0.0% (5.9ms) | Total: 0.0% (5.9ms) | Samples: 6

**Called by:**
- `set` (6)

### `isFailed`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:222` | Self: 0.0% (5.9ms) | Total: 0.0% (5.9ms) | Samples: 5

**Called by:**
- `shapeTurn` (3)
- `shapeTurn` (1)
- `turnViewFrom` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4346` | Self: 0.0% (5.9ms) | Total: 0.0% (5.9ms) | Samples: 5

**Called by:**
- `shapeLiveRows` (5)

### `landSteer`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11424` | Self: 0.0% (5.8ms) | Total: 0.0% (5.8ms) | Samples: 5

**Called by:**
- `reduceEvent` (5)

### `readMember`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:71` | Self: 0.0% (5.8ms) | Total: 0.0% (5.8ms) | Samples: 5

**Called by:**
- `member` (5)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:609` | Self: 0.0% (5.8ms) | Total: 0.0% (5.8ms) | Samples: 5

**Called by:**
- `advance` (5)

### `turnTotals`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11252` | Self: 0.0% (5.7ms) | Total: 0.0% (5.7ms) | Samples: 5

**Called by:**
- `reduceEvent` (3)
- `reduceEvent` (2)

### `turnCopyParts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:25` | Self: 0.0% (5.7ms) | Total: 0.0% (5.7ms) | Samples: 5

**Called by:**
- `shapeTurn` (5)

### `continuationStart`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4243` | Self: 0.0% (5.7ms) | Total: 0.0% (17.2ms) | Samples: 5

**Called by:**
- `turnClock` (16)

**Calls:**
- `isVisiblyEmptyMessage` (11)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:774` | Self: 0.0% (5.7ms) | Total: 0.1% (26.9ms) | Samples: 5

**Called by:**
- `advance` (24)

**Calls:**
- `experimentArm` (8)
- `experimentArm` (7)
- `experimentArm` (2)
- `experimentArm` (1)
- `experimentArm` (1)

### `markPullRequestCommandVersion`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:437` | Self: 0.0% (5.7ms) | Total: 0.0% (5.7ms) | Samples: 5

**Called by:**
- `sorted` (5)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4307` | Self: 0.0% (5.7ms) | Total: 0.9% (178.3ms) | Samples: 5

**Called by:**
- `advance` (164)

**Calls:**
- `gridMark` (104)
- `gridMark` (39)
- `gridMark` (9)
- `gridMark` (7)

### `drawnTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3650` | Self: 0.0% (5.7ms) | Total: 0.0% (5.7ms) | Samples: 5

**Called by:**
- `shapeTurn` (5)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2925` | Self: 0.0% (5.7ms) | Total: 0.0% (5.7ms) | Samples: 5

**Called by:**
- `notedLiveShape` (3)
- `shapedTurn` (2)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:877` | Self: 0.0% (5.7ms) | Total: 0.0% (8.8ms) | Samples: 5

**Called by:**
- `advance` (8)

**Calls:**
- `bareWorked` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10876` | Self: 0.0% (5.6ms) | Total: 0.0% (5.6ms) | Samples: 5

**Called by:**
- `reduce` (5)

### `base`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:133` | Self: 0.0% (5.6ms) | Total: 0.0% (5.6ms) | Samples: 5

**Called by:**
- `unwrap` (5)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11023` | Self: 0.0% (5.6ms) | Total: 0.0% (5.6ms) | Samples: 5

**Called by:**
- `reduce` (5)

### `isSubagentGroup`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentRows.ts:107` | Self: 0.0% (5.6ms) | Total: 0.0% (5.6ms) | Samples: 5

**Called by:**
- `(anonymous)` (4)
- `(anonymous)` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:689` | Self: 0.0% (5.6ms) | Total: 0.0% (6.5ms) | Samples: 5

**Called by:**
- `advance` (6)

**Calls:**
- `keptPrefix` (1)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:386` | Self: 0.0% (5.6ms) | Total: 1.0% (214.2ms) | Samples: 5

**Called by:**
- `reduceEvent` (194)

**Calls:**
- `reduceRun` (149)
- `reduceRun` (21)
- `reduceRun` (14)
- `reduceRun` (3)
- `reduceRun` (1)
- `reduceRun` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2519` | Self: 0.0% (5.5ms) | Total: 0.0% (8.9ms) | Samples: 5

**Called by:**
- `shapedTurn` (7)
- `notedLiveShape` (1)

**Calls:**
- `experimentArm` (1)
- `experimentArm` (1)
- `experimentArm` (1)

### `withSender`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:401` | Self: 0.0% (5.5ms) | Total: 0.0% (6.8ms) | Samples: 5

**Called by:**
- `reduceEvent` (6)

**Calls:**
- `senderRecord` (1)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:98` | Self: 0.0% (5.5ms) | Total: 0.1% (22.5ms) | Samples: 5

**Called by:**
- `offersShown` (7)
- `foldBackgroundRuns` (6)
- `turnViewFrom` (2)
- `turnArms` (2)
- `turnArms` (1)
- `turnArms` (1)
- `shapeTurn` (1)

**Calls:**
- `storedOverrides` (15)

### `serialOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:17` | Self: 0.0% (5.5ms) | Total: 0.0% (5.5ms) | Samples: 5

**Called by:**
- `markOneRowChange` (4)
- `markOneRowChange` (1)

### `record`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:116` | Self: 0.0% (5.5ms) | Total: 0.0% (5.5ms) | Samples: 5

**Called by:**
- `(anonymous)` (2)
- `tool` (1)
- `longRun` (1)
- `(anonymous)` (1)

### `prevDrawnRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2889` | Self: 0.0% (5.5ms) | Total: 0.0% (9.3ms) | Samples: 5

**Called by:**
- `layoutConversation` (6)
- `layoutConversation` (3)

**Calls:**
- `drawsNothing` (2)
- `hidesEveryCall` (2)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:518` | Self: 0.0% (5.5ms) | Total: 0.1% (22.6ms) | Samples: 5

**Called by:**
- `turnViewFrom` (21)

**Calls:**
- `isVisiblyEmptyMessage` (11)
- `delete` (3)
- `isVisiblyEmptyMessage` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11954` | Self: 0.0% (5.5ms) | Total: 0.0% (7.4ms) | Samples: 5

**Called by:**
- `emit` (7)

**Calls:**
- `copyDataProperties` (2)

### `max`
`[native code]` | Self: 0.0% (5.5ms) | Total: 0.0% (5.5ms) | Samples: 5

**Called by:**
- `retainVisibleReplies` (4)
- `turnTotals` (1)

### `spanTimes`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:83` | Self: 0.0% (5.5ms) | Total: 0.0% (5.5ms) | Samples: 5

**Called by:**
- `wallSpan` (5)

### `turnCopyParts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:42` | Self: 0.0% (5.5ms) | Total: 0.0% (5.5ms) | Samples: 5

**Called by:**
- `shapeTurn` (5)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11995` | Self: 0.0% (5.4ms) | Total: 0.0% (5.4ms) | Samples: 5

**Called by:**
- `emit` (5)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1564` | Self: 0.0% (5.4ms) | Total: 0.9% (187.1ms) | Samples: 5

**Called by:**
- `turnViewFrom` (169)

**Calls:**
- `steadyRows` (114)
- `steadyRows` (26)
- `steadyRows` (14)
- `steadyRows` (7)
- `steadyRows` (3)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12003` | Self: 0.0% (5.4ms) | Total: 0.0% (7.3ms) | Samples: 5

**Called by:**
- `emit` (7)

**Calls:**
- `copyDataProperties` (2)

### `isOwnTurnLine`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1947` | Self: 0.0% (5.4ms) | Total: 0.0% (5.4ms) | Samples: 5

**Called by:**
- `headsIncomingTurn` (3)
- `headsIncomingTurn` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11021` | Self: 0.0% (5.4ms) | Total: 0.0% (5.4ms) | Samples: 5

**Called by:**
- `some` (5)

### `runningCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (5.4ms) | Total: 0.0% (5.4ms) | Samples: 5

**Called by:**
- `lineCall` (3)
- `lineCall` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10874` | Self: 0.0% (5.4ms) | Total: 0.0% (5.4ms) | Samples: 5

**Called by:**
- `reduce` (5)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10712` | Self: 0.0% (5.4ms) | Total: 0.0% (6.6ms) | Samples: 5

**Called by:**
- `reduce` (6)

**Calls:**
- `has` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12020` | Self: 0.0% (5.4ms) | Total: 0.0% (7.8ms) | Samples: 5

**Called by:**
- `emit` (7)

**Calls:**
- `copyDataProperties` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1975` | Self: 0.0% (5.3ms) | Total: 0.0% (5.3ms) | Samples: 5

**Called by:**
- `map` (5)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2720` | Self: 0.0% (5.3ms) | Total: 0.0% (5.3ms) | Samples: 5

**Called by:**
- `shapedTurn` (3)
- `notedLiveShape` (2)

### `promptRecorded`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/handedBack.ts:28` | Self: 0.0% (5.3ms) | Total: 0.0% (5.3ms) | Samples: 5

**Called by:**
- `unsentTaken` (5)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2397` | Self: 0.0% (5.3ms) | Total: 0.0% (5.3ms) | Samples: 5

**Called by:**
- `notedLiveShape` (5)

### `withSubagentLines`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:443` | Self: 0.0% (5.3ms) | Total: 0.0% (5.3ms) | Samples: 5

**Called by:**
- `advance` (5)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:267` | Self: 0.0% (5.3ms) | Total: 0.0% (5.3ms) | Samples: 5

**Called by:**
- `reduceEvent` (5)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:258` | Self: 0.0% (5.3ms) | Total: 0.3% (66.1ms) | Samples: 5

**Called by:**
- `(anonymous)` (39)
- `shapedTurn` (20)

**Calls:**
- `messageRunFoldLook` (54)

### `turnTotals`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11274` | Self: 0.0% (5.2ms) | Total: 0.0% (5.2ms) | Samples: 5

**Called by:**
- `reduceEvent` (3)
- `reduceEvent` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11950` | Self: 0.0% (5.2ms) | Total: 0.0% (10.9ms) | Samples: 5

**Called by:**
- `emit` (10)

**Calls:**
- `copyDataProperties` (5)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3917` | Self: 0.0% (5.2ms) | Total: 0.1% (24.1ms) | Samples: 5

**Called by:**
- `shapeLiveTurn` (22)

**Calls:**
- `lineCall` (9)
- `lineCall` (4)
- `lineCall` (4)

### `isRetryablePrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (5.2ms) | Total: 0.0% (5.2ms) | Samples: 5

**Called by:**
- `retryTargetAt` (5)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10879` | Self: 0.0% (5.2ms) | Total: 0.0% (8.3ms) | Samples: 5

**Called by:**
- `reduce` (8)

**Calls:**
- `landSteer` (3)

### `noticeOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:66` | Self: 0.0% (5.2ms) | Total: 0.0% (5.2ms) | Samples: 5

**Called by:**
- `appendLaneNotice` (5)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:132` | Self: 0.0% (5.2ms) | Total: 0.0% (5.2ms) | Samples: 5

**Called by:**
- `every` (5)

### `exec`
`[native code]` | Self: 0.0% (5.2ms) | Total: 0.0% (6.5ms) | Samples: 5

**Called by:**
- `afterHead` (2)
- `labelledFirst` (1)
- `namedFirst` (1)
- `cliHost` (1)
- `agentSigned` (1)

**Calls:**
- `/^\[from ([^\]\n]{1,110})\]\s+(\S[\s\S]*)$/` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12004` | Self: 0.0% (5.2ms) | Total: 0.0% (9.8ms) | Samples: 5

**Called by:**
- `emit` (9)

**Calls:**
- `copyDataProperties` (4)

### `prefixFlatMap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:139` | Self: 0.0% (5.1ms) | Total: 0.0% (5.1ms) | Samples: 5

**Called by:**
- `read` (5)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:320` | Self: 0.0% (5.1ms) | Total: 0.0% (14.8ms) | Samples: 5

**Called by:**
- `reduceEvent` (4)
- `endAssistantSegment` (3)
- `reduceEvent` (3)
- `reduceEvent` (2)
- `reduceEvent` (1)
- `markBackgroundCall` (1)

**Calls:**
- `noteChange` (5)
- `noteChange` (2)
- `get` (1)
- `noteChange` (1)

### `latestRunSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (5.1ms) | Total: 0.0% (5.1ms) | Samples: 5

**Called by:**
- `liveFoldHidesWork` (5)

### `pullRequestRowKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:453` | Self: 0.0% (5.1ms) | Total: 0.0% (5.1ms) | Samples: 5

**Called by:**
- `set` (5)

### `unwrap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:231` | Self: 0.0% (5.1ms) | Total: 0.0% (5.1ms) | Samples: 5

**Called by:**
- `runIn` (5)

### `compound`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:128` | Self: 0.0% (5.0ms) | Total: 0.0% (5.0ms) | Samples: 5

**Called by:**
- `list` (5)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4322` | Self: 0.0% (5.0ms) | Total: 0.0% (7.6ms) | Samples: 5

**Called by:**
- `advance` (7)

**Calls:**
- `drawsNothing` (1)
- `hidesEveryCall` (1)

### `foregroundAgents`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (5.0ms) | Total: 0.0% (5.0ms) | Samples: 4

**Called by:**
- `codexLiveTurn` (4)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:871` | Self: 0.0% (5.0ms) | Total: 0.0% (8.1ms) | Samples: 5

**Called by:**
- `advance` (8)

**Calls:**
- `idleCompactingLine` (2)
- `idleCompactingLine` (1)

### `promptRecorded`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/handedBack.ts:30` | Self: 0.0% (5.0ms) | Total: 0.0% (5.0ms) | Samples: 5

**Called by:**
- `unsentTaken` (5)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:208` | Self: 0.0% (5.0ms) | Total: 0.0% (5.0ms) | Samples: 5

**Called by:**
- `withSubagentLines` (3)
- `turnViewFrom` (2)

### `copyLayoutRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4081` | Self: 0.0% (4.9ms) | Total: 1.7% (341.6ms) | Samples: 4

**Called by:**
- `freshLayoutArrays` (306)

**Calls:**
- `set` (217)
- `subarray` (85)

### `prefixFlatMap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:145` | Self: 0.0% (4.9ms) | Total: 0.0% (16.2ms) | Samples: 4

**Called by:**
- `read` (14)

**Calls:**
- `(anonymous)` (4)
- `(anonymous)` (4)
- `(anonymous)` (1)
- `(anonymous)` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4210` | Self: 0.0% (4.9ms) | Total: 0.1% (25.7ms) | Samples: 5

**Called by:**
- `advance` (24)

**Calls:**
- `rowEdge` (10)
- `prevDrawnRow` (6)
- `nextDrawnRow` (2)
- `rowEdge` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10974` | Self: 0.0% (4.8ms) | Total: 0.0% (4.8ms) | Samples: 4

**Called by:**
- `reduce` (4)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2694` | Self: 0.0% (4.8ms) | Total: 0.1% (21.1ms) | Samples: 4

**Called by:**
- `flatIntoArrayWithCallback` (19)

**Calls:**
- `filter` (15)

### `lateSteersLast`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (4.8ms) | Total: 0.0% (4.8ms) | Samples: 4

**Called by:**
- `shapedTurn` (4)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:184` | Self: 0.0% (4.8ms) | Total: 0.0% (4.8ms) | Samples: 4

**Called by:**
- `turnViewFrom` (3)
- `withSubagentLines` (1)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4567` | Self: 0.0% (4.8ms) | Total: 0.0% (4.8ms) | Samples: 4

**Called by:**
- `codexLiveTurn` (4)

### `hiddenInBackground`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts:202` | Self: 0.0% (4.8ms) | Total: 0.0% (4.8ms) | Samples: 4

**Called by:**
- `(anonymous)` (4)

### `footerWorkingGapLook`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:308` | Self: 0.0% (4.8ms) | Total: 0.0% (4.8ms) | Samples: 4

**Called by:**
- `transcriptGap` (4)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` | Self: 0.0% (4.8ms) | Total: 0.0% (4.8ms) | Samples: 4

**Called by:**
- `reduceEvent` (4)

### `spanTimes`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:84` | Self: 0.0% (4.6ms) | Total: 0.0% (4.6ms) | Samples: 4

**Called by:**
- `turnWork` (3)
- `wallSpan` (1)

### `turnClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (4.6ms) | Total: 0.0% (4.6ms) | Samples: 4

**Called by:**
- `shapeLiveRows` (4)

### `views`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:891` | Self: 0.0% (4.6ms) | Total: 0.0% (4.6ms) | Samples: 4

**Called by:**
- `publishedSubagentViews` (4)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11975` | Self: 0.0% (4.6ms) | Total: 0.0% (11.0ms) | Samples: 4

**Called by:**
- `emit` (10)

**Calls:**
- `includes` (5)
- `copyDataProperties` (1)

### `noteKeptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:45` | Self: 0.0% (4.6ms) | Total: 0.0% (4.6ms) | Samples: 4

**Called by:**
- `sorted` (4)

### `activityFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:374` | Self: 0.0% (4.5ms) | Total: 0.0% (4.5ms) | Samples: 4

**Called by:**
- `rowFindings` (4)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4319` | Self: 0.0% (4.5ms) | Total: 0.0% (6.5ms) | Samples: 4

**Called by:**
- `advance` (6)

**Calls:**
- `drawsNothing` (1)
- `drawsNothing` (1)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:176` | Self: 0.0% (4.5ms) | Total: 0.0% (4.5ms) | Samples: 4

**Called by:**
- `withSubagentLines` (3)
- `turnViewFrom` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3972` | Self: 0.0% (4.5ms) | Total: 0.5% (110.5ms) | Samples: 4

**Called by:**
- `shapeLiveTurn` (99)

**Calls:**
- `liveFoldHidesWork` (28)
- `liveFoldHidesWork` (22)
- `liveFoldHidesWork` (20)
- `liveFoldHidesWork` (15)
- `liveFoldHidesWork` (6)
- `liveFoldHidesWork` (2)
- `liveFoldHidesWork` (1)
- `liveFoldHidesWork` (1)

### `isAgentPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2158` | Self: 0.0% (4.5ms) | Total: 0.0% (4.5ms) | Samples: 4

**Called by:**
- `shapeTurn` (4)

### `harnessIntoStretches`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2185` | Self: 0.0% (4.5ms) | Total: 0.0% (4.5ms) | Samples: 4

**Called by:**
- `shapedTurn` (4)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:519` | Self: 0.0% (4.5ms) | Total: 0.0% (4.5ms) | Samples: 4

**Called by:**
- `turnViewFrom` (4)

### `Symbol`
`[native code]` | Self: 0.0% (4.5ms) | Total: 0.0% (4.5ms) | Samples: 4

**Called by:**
- `delete` (4)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12035` | Self: 0.0% (4.5ms) | Total: 0.0% (4.5ms) | Samples: 4

**Called by:**
- `emit` (4)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:770` | Self: 0.0% (4.5ms) | Total: 0.0% (4.5ms) | Samples: 4

**Called by:**
- `advance` (4)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2494` | Self: 0.0% (4.5ms) | Total: 0.0% (8.0ms) | Samples: 4

**Called by:**
- `shapedTurn` (4)
- `notedLiveShape` (3)

**Calls:**
- `Set` (3)

### `markBackgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11154` | Self: 0.0% (4.5ms) | Total: 0.0% (4.5ms) | Samples: 4

**Called by:**
- `reduceEvent` (4)

### `isTakeaway`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4996` | Self: 0.0% (4.4ms) | Total: 0.0% (4.4ms) | Samples: 4

**Called by:**
- `answerAt` (4)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4322` | Self: 0.0% (4.4ms) | Total: 0.0% (18.4ms) | Samples: 4

**Called by:**
- `shapeLiveRows` (17)

**Calls:**
- `assign` (5)
- `liveClock` (2)
- `liveClock` (2)
- `liveClock` (2)
- `liveClock` (2)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:184` | Self: 0.0% (4.4ms) | Total: 0.0% (4.4ms) | Samples: 4

**Called by:**
- `reduceEvent` (4)

### `keepsOwnRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (4.4ms) | Total: 0.0% (4.4ms) | Samples: 4

**Called by:**
- `(anonymous)` (4)

### `/^(?:(?:let me\|i['\u2019]ll\|i will) (?:check\|read\|look\|inspect\|search\|run\|test\|review\|verify\|wait)\|(?:i['\u2019]m \|i am )?(?:checking\|reading\|looking\|inspecting\|searching\|running\|testing\|reviewing\|verifying\|waiting))\b/i`
`[native code]` | Self: 0.0% (4.4ms) | Total: 0.0% (4.4ms) | Samples: 4

**Called by:**
- `(anonymous)` (4)

### `backgroundFooters`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3280` | Self: 0.0% (4.4ms) | Total: 0.0% (4.4ms) | Samples: 4

**Called by:**
- `shapeTurn` (4)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1515` | Self: 0.0% (4.4ms) | Total: 0.0% (4.4ms) | Samples: 4

**Called by:**
- `turnViewFrom` (4)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10890` | Self: 0.0% (4.3ms) | Total: 0.0% (4.3ms) | Samples: 4

**Called by:**
- `reduce` (4)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12012` | Self: 0.0% (4.3ms) | Total: 0.0% (4.3ms) | Samples: 4

**Called by:**
- `emit` (4)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9919` | Self: 0.0% (4.3ms) | Total: 0.0% (5.6ms) | Samples: 4

**Called by:**
- `reduce` (5)

**Calls:**
- `toLowerCase` (1)

### `shape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4951` | Self: 0.0% (4.3ms) | Total: 0.0% (4.3ms) | Samples: 4

**Called by:**
- `codexRuns` (4)

### `(module)`
`/tmp/ptb6prof/bench-advance.ts:13` | Self: 0.0% (4.3ms) | Total: 97.8% (19.37s) | Samples: 4

**Calls:**
- `advance` (7464)
- `advance` (6415)
- `advance` (3448)
- `advance` (116)
- `advance` (22)
- `advance` (10)
- `advance` (3)
- `advance` (2)
- `advance` (2)
- `advance` (1)
- `advance` (1)
- `advance` (1)
- `advance` (1)
- `advance` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:504` | Self: 0.0% (4.3ms) | Total: 0.0% (4.3ms) | Samples: 4

**Called by:**
- `some` (4)

### `visibleToolItems`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:21` | Self: 0.0% (4.3ms) | Total: 0.2% (45.5ms) | Samples: 4

**Called by:**
- `hidesEveryCall` (40)

**Calls:**
- `filter` (36)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` | Self: 0.0% (4.3ms) | Total: 0.0% (4.3ms) | Samples: 4

**Called by:**
- `incomingPrompt` (4)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:505` | Self: 0.0% (4.3ms) | Total: 0.3% (62.6ms) | Samples: 4

**Called by:**
- `turnViewFrom` (55)

**Calls:**
- `Set` (34)
- `map` (17)

### `shownQueue`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (4.3ms) | Total: 0.0% (4.3ms) | Samples: 4

**Called by:**
- `emitNow` (4)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (4.3ms) | Total: 0.0% (4.3ms) | Samples: 4

**Called by:**
- `shapeLiveRows` (4)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10982` | Self: 0.0% (4.2ms) | Total: 0.0% (5.4ms) | Samples: 4

**Called by:**
- `reduce` (5)

**Calls:**
- `includes` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11988` | Self: 0.0% (4.2ms) | Total: 0.0% (6.3ms) | Samples: 4

**Called by:**
- `emit` (6)

**Calls:**
- `copyDataProperties` (2)

### `turnFoldStyle`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts` | Self: 0.0% (4.2ms) | Total: 0.0% (4.2ms) | Samples: 4

**Called by:**
- `turnArms` (4)

### `opensBackgroundTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2003` | Self: 0.0% (4.2ms) | Total: 0.0% (4.2ms) | Samples: 4

**Called by:**
- `gridMark` (4)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4876` | Self: 0.0% (4.2ms) | Total: 0.1% (21.6ms) | Samples: 4

**Called by:**
- `shapeLiveRows` (20)

**Calls:**
- `latestRunSteps` (5)
- `latestRunSteps` (5)
- `latestRunSteps` (4)
- `steps` (1)
- `latestRunSteps` (1)

### `pullRequestRowKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:449` | Self: 0.0% (4.2ms) | Total: 0.0% (4.2ms) | Samples: 4

**Called by:**
- `set` (4)

### `rowFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:424` | Self: 0.0% (4.2ms) | Total: 0.0% (5.1ms) | Samples: 4

**Called by:**
- `pullRequestRowKey` (5)

**Calls:**
- `activityFindings` (1)

### `compactionRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` | Self: 0.0% (4.2ms) | Total: 0.0% (4.2ms) | Samples: 4

**Called by:**
- `reduceEvent` (3)
- `reduceEvent` (1)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:531` | Self: 0.0% (4.2ms) | Total: 0.0% (4.2ms) | Samples: 4

**Called by:**
- `turnViewFrom` (4)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10682` | Self: 0.0% (4.1ms) | Total: 0.0% (4.1ms) | Samples: 4

**Called by:**
- `reduce` (4)

### `gridLength`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:5` | Self: 0.0% (4.1ms) | Total: 0.0% (8.4ms) | Samples: 4

**Called by:**
- `layoutConversation` (5)
- `liveStepGap` (3)

**Calls:**
- `find` (4)

### `shellCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:7` | Self: 0.0% (4.1ms) | Total: 0.0% (4.1ms) | Samples: 4

**Called by:**
- `pullRequestSourceCommand` (4)

### `markTranscriptSummaryVersion`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:440` | Self: 0.0% (4.1ms) | Total: 0.0% (4.1ms) | Samples: 4

**Called by:**
- `sorted` (4)

### `deref`
`[native code]` | Self: 0.0% (4.1ms) | Total: 0.0% (4.1ms) | Samples: 4

**Called by:**
- `read` (4)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:502` | Self: 0.0% (4.1ms) | Total: 0.0% (8.5ms) | Samples: 4

**Called by:**
- `turnViewFrom` (8)

**Calls:**
- `max` (4)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9931` | Self: 0.0% (4.1ms) | Total: 0.0% (4.1ms) | Samples: 4

**Called by:**
- `reduce` (4)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12006` | Self: 0.0% (4.1ms) | Total: 0.0% (6.4ms) | Samples: 4

**Called by:**
- `emit` (6)

**Calls:**
- `copyDataProperties` (2)

### `text`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:39` | Self: 0.0% (4.0ms) | Total: 0.0% (4.0ms) | Samples: 4

**Called by:**
- `(anonymous)` (4)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:375` | Self: 0.0% (4.0ms) | Total: 0.5% (114.3ms) | Samples: 4

**Called by:**
- `runIn` (104)

**Calls:**
- `lex` (57)
- `lex` (23)
- `lex` (12)
- `lex` (5)
- `lex` (3)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:332` | Self: 0.0% (4.0ms) | Total: 0.0% (4.0ms) | Samples: 4

**Called by:**
- `reduceEvent` (4)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2767` | Self: 0.0% (4.0ms) | Total: 0.0% (9.7ms) | Samples: 4

**Called by:**
- `flatIntoArrayWithCallback` (9)

**Calls:**
- `out` (4)
- `some` (1)

### `lex`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:514` | Self: 0.0% (4.0ms) | Total: 0.0% (5.0ms) | Samples: 4

**Called by:**
- `simpleCommands` (5)

**Calls:**
- `slice` (1)

### `/&&\|\\|\\|\|\$\(\|[;\n&\|()]\|(?:(?:\\[^\s]\|(?!\$\()[^\s;&\|()]))+/g`
`[native code]` | Self: 0.0% (4.0ms) | Total: 0.0% (4.0ms) | Samples: 4

**Called by:**
- `shellCommands` (4)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:376` | Self: 0.0% (3.9ms) | Total: 0.0% (3.9ms) | Samples: 4

**Called by:**
- `runIn` (4)

### `compound`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts` | Self: 0.0% (3.9ms) | Total: 0.0% (3.9ms) | Samples: 4

**Called by:**
- `list` (4)

### `/(?:edit\|write\|patch\|replace\|notebookedit)/`
`[native code]` | Self: 0.0% (3.8ms) | Total: 0.0% (3.8ms) | Samples: 3

**Called by:**
- `reduceEvent` (3)

### `reduceRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:428` | Self: 0.0% (3.6ms) | Total: 0.0% (3.6ms) | Samples: 3

**Called by:**
- `reduce` (3)

### `isTakeaway`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4997` | Self: 0.0% (3.6ms) | Total: 0.0% (4.6ms) | Samples: 3

**Called by:**
- `answerAt` (2)
- `repliesIn` (2)

**Calls:**
- ````/\?\|```\|~~~\|\n\s*\n\|^\s*(?:[-*+]\|\d+[.)])\s\|\]\(\|https?:\/\//m```` (1)

### `ownSteerIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4015` | Self: 0.0% (3.6ms) | Total: 0.0% (11.7ms) | Samples: 3

**Called by:**
- `livesUnderHeader` (10)

**Calls:**
- `isVisiblyEmptyMessage` (3)
- `isVisiblyEmptyMessage` (2)
- `isVisiblyEmptyMessage` (1)
- `isVisiblyEmptyMessage` (1)

### `views`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` | Self: 0.0% (3.6ms) | Total: 0.0% (3.6ms) | Samples: 3

**Called by:**
- `publishedSubagentViews` (3)

### `steps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4908` | Self: 0.0% (3.6ms) | Total: 0.0% (6.6ms) | Samples: 3

**Called by:**
- `latestRunSteps` (5)
- `liveFoldHidesWork` (1)

**Calls:**
- `filter` (3)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts` | Self: 0.0% (3.6ms) | Total: 0.0% (3.6ms) | Samples: 3

**Called by:**
- `filter` (2)
- `visibleToolItems` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2440` | Self: 0.0% (3.6ms) | Total: 0.1% (33.3ms) | Samples: 3

**Called by:**
- `shapedTurn` (17)
- `notedLiveShape` (12)

**Calls:**
- `turnClock` (17)
- `turnClock` (6)
- `turnClock` (2)
- `turnClock` (1)

### `turnWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:145` | Self: 0.0% (3.6ms) | Total: 0.0% (3.6ms) | Samples: 3

**Called by:**
- `shapeTurn` (3)

### `chunked`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:47` | Self: 0.0% (3.6ms) | Total: 0.0% (3.6ms) | Samples: 3

**Called by:**
- `say` (2)
- `think` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:974` | Self: 0.0% (3.6ms) | Total: 0.1% (25.3ms) | Samples: 3

**Called by:**
- `advance` (22)

**Calls:**
- `settleNextSteps` (6)
- `settleNextSteps` (4)
- `settleNextSteps` (3)
- `settleNextSteps` (3)
- `settleNextSteps` (2)
- `settleNextSteps` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4430` | Self: 0.0% (3.6ms) | Total: 0.0% (4.6ms) | Samples: 3

**Called by:**
- `advance` (4)

**Calls:**
- `footerAfter` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10993` | Self: 0.0% (3.5ms) | Total: 0.0% (3.5ms) | Samples: 3

**Called by:**
- `findIndex` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:938` | Self: 0.0% (3.5ms) | Total: 0.0% (16.2ms) | Samples: 3

**Called by:**
- `advance` (15)

**Calls:**
- `findIndex` (12)

### `lastWalkthrough`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/walkthroughModel.ts:156` | Self: 0.0% (3.5ms) | Total: 0.0% (3.5ms) | Samples: 3

**Called by:**
- `shapeTurn` (3)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:515` | Self: 0.0% (3.5ms) | Total: 0.0% (12.4ms) | Samples: 3

**Called by:**
- `turnViewFrom` (11)

**Calls:**
- `add` (8)

### `settleNextSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1115` | Self: 0.0% (3.5ms) | Total: 0.0% (3.5ms) | Samples: 3

**Called by:**
- `turnViewFrom` (3)

### `pullRequestRowKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:452` | Self: 0.0% (3.5ms) | Total: 1.2% (238.7ms) | Samples: 3

**Called by:**
- `set` (217)
- `putOrder` (1)

**Calls:**
- `rowFindings` (191)
- `replyFindings` (17)
- `rowFindings` (5)
- `rowFindings` (1)
- `rowFindings` (1)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:170` | Self: 0.0% (3.5ms) | Total: 0.0% (3.5ms) | Samples: 3

**Called by:**
- `shapedTurn` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:869` | Self: 0.0% (3.5ms) | Total: 0.0% (14.4ms) | Samples: 3

**Called by:**
- `advance` (13)

**Calls:**
- `appendLaneNotice` (9)
- `appendLaneNotice` (1)

### `performIteration`
`[native code]` | Self: 0.0% (3.5ms) | Total: 0.0% (4.6ms) | Samples: 3

**Called by:**
- `reduceEvent` (3)
- `turnChangedFiles` (1)

**Calls:**
- `entries` (1)

### `workKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3350` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `shapeTurn` (3)

### `awaitsPermission`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/toolGroups.ts` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `(anonymous)` (3)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2362` | Self: 0.0% (3.4ms) | Total: 0.0% (9.1ms) | Samples: 3

**Called by:**
- `shapedTurn` (8)

**Calls:**
- `drawnTurn` (5)

### `settleNextSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1105` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `turnViewFrom` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10434` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `reduce` (3)

### `repliesIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2067` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `shapeTurn` (3)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11990` | Self: 0.0% (3.4ms) | Total: 0.0% (7.6ms) | Samples: 3

**Called by:**
- `emit` (7)

**Calls:**
- `copyDataProperties` (4)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11981` | Self: 0.0% (3.4ms) | Total: 0.0% (6.8ms) | Samples: 3

**Called by:**
- `emit` (6)

**Calls:**
- `copyDataProperties` (3)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11941` | Self: 0.0% (3.4ms) | Total: 0.0% (7.8ms) | Samples: 3

**Called by:**
- `emit` (7)

**Calls:**
- `copyDataProperties` (4)

### `stopSeesTurnOpen`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9370` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `reduceEvent` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:676` | Self: 0.0% (3.4ms) | Total: 0.4% (81.7ms) | Samples: 3

**Called by:**
- `advance` (73)

**Calls:**
- `read` (29)
- `read` (12)
- `read` (9)
- `read` (6)
- `read` (6)
- `read` (3)
- `read` (2)
- `read` (1)
- `foldedBackgroundIds` (1)
- `foldedBackgroundIds` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12024` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `emit` (3)

### `isVisiblyEmptyText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:9` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `isVisiblyEmptyMessage` (3)

### `isPullRequestCommand`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:165` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `(anonymous)` (3)

### `textFromContent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:288` | Self: 0.0% (3.3ms) | Total: 0.0% (5.5ms) | Samples: 3

**Called by:**
- `reduceEvent` (5)

**Calls:**
- `map` (2)

### `settleNextSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1113` | Self: 0.0% (3.3ms) | Total: 0.0% (4.3ms) | Samples: 3

**Called by:**
- `turnViewFrom` (4)

**Calls:**
- `Map` (1)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:255` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `reduceEvent` (3)

### `visibleToolItems`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:23` | Self: 0.0% (3.3ms) | Total: 0.0% (4.6ms) | Samples: 3

**Called by:**
- `hidesEveryCall` (4)

**Calls:**
- `(anonymous)` (1)

### `isTakeaway`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4990` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `answerAt` (3)

### `replace`
`[native code]` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `bareSender` (1)
- `saysTitle` (1)
- `replace` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11915` | Self: 0.0% (3.3ms) | Total: 0.0% (13.6ms) | Samples: 3

**Called by:**
- `emit` (13)

**Calls:**
- `copyDataProperties` (10)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `emitNow` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10969` | Self: 0.0% (3.3ms) | Total: 0.0% (4.5ms) | Samples: 3

**Called by:**
- `reduce` (4)

**Calls:**
- `isCodexSleep` (1)

### `markAgent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/perf.ts` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `reduceEvent` (3)

### `views`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:916` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `publishedSubagentViews` (3)

### `fromEntries`
`[native code]` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `takeChangedProgress` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9926` | Self: 0.0% (3.3ms) | Total: 0.0% (7.2ms) | Samples: 3

**Called by:**
- `reduce` (6)

**Calls:**
- `/(?:edit\|write\|patch\|replace\|notebookedit)/` (3)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:96` | Self: 0.0% (3.3ms) | Total: 0.0% (19.3ms) | Samples: 3

**Called by:**
- `shapeLiveRows` (6)
- `foldBackgroundRuns` (5)
- `foldsInOrder` (2)
- `shapeTurn` (2)
- `turnViewFrom` (1)
- `shapeTurn` (1)

**Calls:**
- `settingArms` (13)
- `settingArms` (1)

### `lex`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:466` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `simpleCommands` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10866` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `reduce` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:727` | Self: 0.0% (3.3ms) | Total: 0.0% (9.8ms) | Samples: 3

**Called by:**
- `advance` (9)

**Calls:**
- `filter` (6)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:301` | Self: 0.0% (3.3ms) | Total: 1.3% (270.5ms) | Samples: 3

**Called by:**
- `reduceEvent` (189)
- `reduceEvent` (19)
- `reduceEvent` (17)
- `markBackgroundCall` (12)
- `endAssistantSegment` (5)
- `reduceEvent` (3)
- `reduceEvent` (1)
- `reduceEvent` (1)

**Calls:**
- `pullRequestRowKey` (217)
- `pullRequestRowKey` (18)
- `pullRequestRowKey` (5)
- `pullRequestRowKey` (4)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:201` | Self: 0.0% (3.3ms) | Total: 0.0% (5.4ms) | Samples: 3

**Called by:**
- `reduceEvent` (5)

**Calls:**
- `copyDataProperties` (2)

### `noteReplace`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11779` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `emitNow` (3)

### `out`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2565` | Self: 0.0% (3.3ms) | Total: 0.0% (16.4ms) | Samples: 3

**Called by:**
- `(anonymous)` (11)
- `(anonymous)` (4)

**Calls:**
- `staysOut` (8)
- `staysOut` (2)
- `staysOut` (1)
- `staysOut` (1)

### `answeringPerson`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1357` | Self: 0.0% (3.3ms) | Total: 0.0% (15.7ms) | Samples: 3

**Called by:**
- `shapedTurn` (14)

**Calls:**
- `isVisiblyEmptyMessage` (7)
- `isVisiblyEmptyMessage` (3)
- `isVisiblyEmptyMessage` (1)

### `cutLongRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts:32` | Self: 0.0% (3.2ms) | Total: 0.1% (35.3ms) | Samples: 2

**Called by:**
- `shapedTurn` (19)
- `(anonymous)` (12)

**Calls:**
- `runParts` (29)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9961` | Self: 0.0% (3.2ms) | Total: 0.0% (4.2ms) | Samples: 3

**Called by:**
- `reduce` (4)

**Calls:**
- `turnStopCause` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:505` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `map` (3)

### `shellCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:138` | Self: 0.0% (3.2ms) | Total: 0.2% (43.0ms) | Samples: 3

**Called by:**
- `pullRequestSourceCommand` (41)

**Calls:**
- `list` (31)
- `list` (3)
- `list` (2)
- `list` (1)
- `list` (1)

### `promptRecorded`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/handedBack.ts:27` | Self: 0.0% (3.2ms) | Total: 0.0% (4.4ms) | Samples: 3

**Called by:**
- `unsentTaken` (4)

**Calls:**
- `delete` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1416` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `some` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:841` | Self: 0.0% (3.2ms) | Total: 0.0% (4.4ms) | Samples: 3

**Called by:**
- `advance` (4)

**Calls:**
- `foldedWithoutWork` (1)

### `lex`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:513` | Self: 0.0% (3.2ms) | Total: 0.3% (62.6ms) | Samples: 3

**Called by:**
- `simpleCommands` (57)

**Calls:**
- `readWord` (31)
- `readWord` (22)
- `readWord` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1484` | Self: 0.0% (3.2ms) | Total: 9.0% (1.78s) | Samples: 3

**Called by:**
- `turnViewFrom` (1601)

**Calls:**
- `notedLiveShape` (946)
- `notedLiveShape` (175)
- `shapeTurn` (50)
- `shapeTurn` (43)
- `shapeTurn` (26)
- `shapeTurn` (25)
- `shapeTurn` (22)
- `shapeTurn` (19)
- `shapeTurn` (18)
- `shapeTurn` (17)
- `shapeTurn` (15)
- `shapeTurn` (13)
- `shapeTurn` (11)
- `shapeTurn` (11)
- `shapeTurn` (11)
- `shapeTurn` (9)
- `shapeTurn` (8)
- `shapeTurn` (8)
- `shapeTurn` (8)
- `shapeTurn` (8)
- `shapeTurn` (8)
- `shapeTurn` (7)
- `shapeTurn` (6)
- `shapeTurn` (6)
- `shapeTurn` (6)
- `shapeTurn` (5)
- `shapeTurn` (5)
- `shapeTurn` (5)
- `shapeTurn` (4)
- `shapeTurn` (4)
- `shapeTurn` (4)
- `shapeTurn` (4)
- `shapeTurn` (4)
- `shapeTurn` (4)
- `shapeTurn` (3)
- `shapedLiveTurn` (3)
- `shapeTurn` (3)
- `shapeTurn` (3)
- `shapeTurn` (3)
- `shapeTurn` (3)
- `shapeTurn` (3)
- `shapeTurn` (3)
- `shapeTurn` (3)
- `shapeTurn` (2)
- `notedLiveShape` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `notedLiveShape` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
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
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1406` | Self: 0.0% (3.2ms) | Total: 0.0% (16.9ms) | Samples: 3

**Called by:**
- `turnViewFrom` (15)

**Calls:**
- `filter` (12)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:400` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `runIn` (3)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2282` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `shapedTurn` (3)

### `earlierRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `liveFoldHidesWork` (3)

### `/^[A-Za-z_]\w*\+?=$/`
`[native code]` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `simpleCommands` (3)

### `noticeUnderFooter`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1956` | Self: 0.0% (3.2ms) | Total: 0.0% (6.5ms) | Samples: 3

**Called by:**
- `gridMark` (6)

**Calls:**
- `rowMark` (2)
- `rowMark` (1)

### `compound`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:85` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `list` (3)

### `keepsReplyRoom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2738` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `rowEdge` (3)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11924` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `emit` (3)

### `setDelivery`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:13081` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `reduceEvent` (3)

### `steadyRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1609` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `shapedTurn` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:833` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `advance` (3)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4572` | Self: 0.0% (3.1ms) | Total: 0.1% (23.8ms) | Samples: 3

**Called by:**
- `codexLiveTurn` (21)

**Calls:**
- `think` (7)
- `think` (7)
- `think` (3)
- `think` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3016` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `shapedTurn` (2)
- `notedLiveShape` (1)

### `turnWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:135` | Self: 0.0% (3.1ms) | Total: 0.0% (7.9ms) | Samples: 3

**Called by:**
- `shapeTurn` (7)

**Calls:**
- `some` (4)

### `record`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:115` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `(anonymous)` (1)
- `(anonymous)` (1)
- `prompt` (1)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:377` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `runIn` (3)

### `think`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4564` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `liveClock` (3)

### `bareWorked`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `turnViewFrom` (3)

### `isContinuationFooter`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2939` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `footerEdge` (3)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2695` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9950` | Self: 0.0% (3.1ms) | Total: 0.0% (5.3ms) | Samples: 3

**Called by:**
- `reduce` (5)

**Calls:**
- `clearPlanScope` (1)
- `clearPlanScope` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4434` | Self: 0.0% (3.1ms) | Total: 0.0% (6.6ms) | Samples: 3

**Called by:**
- `advance` (6)

**Calls:**
- `copyDataProperties` (3)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12008` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `emit` (3)

### `markOneRowChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:29` | Self: 0.0% (3.1ms) | Total: 0.0% (4.2ms) | Samples: 3

**Called by:**
- `sorted` (4)

**Calls:**
- `serialOf` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:208` | Self: 0.0% (3.1ms) | Total: 0.0% (9.7ms) | Samples: 3

**Called by:**
- `reduceEvent` (9)

**Calls:**
- `imagesFromContent` (4)
- `imagesFromContent` (1)
- `imagesFromContent` (1)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4548` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `codexLiveTurn` (2)
- `codexLiveTurn` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 1

**Called by:**
- `forEach` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10447` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `reduce` (3)

### `lastWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:153` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `shapeTurn` (3)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12002` | Self: 0.0% (3.0ms) | Total: 0.0% (18.5ms) | Samples: 3

**Called by:**
- `emit` (17)

**Calls:**
- `shownQueue` (10)
- `shownQueue` (4)

### `carryOpenCalls`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9576` | Self: 0.0% (3.0ms) | Total: 0.0% (3.0ms) | Samples: 3

**Called by:**
- `reduceEvent` (3)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:301` | Self: 0.0% (3.0ms) | Total: 0.0% (6.3ms) | Samples: 3

**Called by:**
- `cachedToolFindings` (6)

**Calls:**
- `matchAll` (3)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11969` | Self: 0.0% (3.0ms) | Total: 0.0% (7.5ms) | Samples: 3

**Called by:**
- `emit` (7)

**Calls:**
- `copyDataProperties` (4)

### `compactionRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:621` | Self: 0.0% (3.0ms) | Total: 0.0% (3.0ms) | Samples: 3

**Called by:**
- `settleCompactions` (3)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2403` | Self: 0.0% (3.0ms) | Total: 0.0% (10.9ms) | Samples: 3

**Called by:**
- `filter` (10)

**Calls:**
- `isVisiblyEmptyMessage` (4)
- `drawsNoWork` (2)
- `onlyQuietThoughts` (1)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4868` | Self: 0.0% (3.0ms) | Total: 0.1% (24.3ms) | Samples: 3

**Called by:**
- `shapeLiveRows` (22)

**Calls:**
- `earlierRun` (11)
- `some` (4)
- `earlierRun` (3)
- `earlierRun` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10373` | Self: 0.0% (3.0ms) | Total: 0.0% (3.0ms) | Samples: 3

**Called by:**
- `reduce` (3)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:254` | Self: 0.0% (3.0ms) | Total: 0.0% (7.3ms) | Samples: 3

**Called by:**
- `reduceEvent` (7)

**Calls:**
- `startsSession` (4)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:197` | Self: 0.0% (2.9ms) | Total: 0.0% (2.9ms) | Samples: 3

**Called by:**
- `reduceEvent` (3)

### `shapedLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3641` | Self: 0.0% (2.9ms) | Total: 0.0% (2.9ms) | Samples: 3

**Called by:**
- `shapedTurn` (3)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:288` | Self: 0.0% (2.9ms) | Total: 0.0% (2.9ms) | Samples: 3

**Called by:**
- `reduceEvent` (2)
- `reduceEvent` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11991` | Self: 0.0% (2.9ms) | Total: 0.0% (2.9ms) | Samples: 3

**Called by:**
- `emit` (3)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3908` | Self: 0.0% (2.9ms) | Total: 0.0% (2.9ms) | Samples: 2

**Called by:**
- `shapeLiveTurn` (2)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:788` | Self: 0.0% (2.5ms) | Total: 0.0% (4.7ms) | Samples: 2

**Called by:**
- `advance` (4)

**Calls:**
- `isAnswer` (1)
- `isAnswer` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10996` | Self: 0.0% (2.5ms) | Total: 0.5% (109.5ms) | Samples: 2

**Called by:**
- `reduce` (98)

**Calls:**
- `mergeToolItem` (20)
- `mergeToolItem` (17)
- `mergeToolItem` (11)
- `mergeToolItem` (9)
- `mergeToolItem` (8)
- `mergeToolItem` (5)
- `mergeToolItem` (4)
- `mergeToolItem` (4)
- `mergeToolItem` (3)
- `mergeToolItem` (3)
- `mergeToolItem` (3)
- `mergeToolItem` (2)
- `mergeToolItem` (2)
- `mergeToolItem` (1)
- `mergeToolItem` (1)
- `mergeToolItem` (1)
- `withRecipient` (1)
- `mergeToolItem` (1)

### `markBackgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11168` | Self: 0.0% (2.5ms) | Total: 0.0% (2.5ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `isArray`
`[native code]` | Self: 0.0% (2.5ms) | Total: 0.0% (2.5ms) | Samples: 2

**Called by:**
- `recordedPromptParts` (1)
- `pasteRanges` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11861` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `emit` (2)

### `sameShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1647` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `steadyRows` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3443` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `(anonymous)` (2)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:191` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `withSubagentLines` (2)

### `answeringPerson`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1349` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `runningCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4659` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `lineCall` (1)
- `lineCall` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2667` | Self: 0.0% (2.4ms) | Total: 0.0% (3.3ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)
- `notedLiveShape` (1)

**Calls:**
- `every` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2830` | Self: 0.0% (2.4ms) | Total: 0.0% (6.6ms) | Samples: 2

**Called by:**
- `shapedTurn` (6)

**Calls:**
- `push` (2)
- `outside` (2)

### `rowMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `noticeUnderFooter` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2472` | Self: 0.0% (2.4ms) | Total: 0.0% (9.3ms) | Samples: 2

**Called by:**
- `shapedTurn` (8)

**Calls:**
- `lastWalkthrough` (3)
- `lastWalkthrough` (2)
- `lastWalkthrough` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:769` | Self: 0.0% (2.4ms) | Total: 0.5% (104.7ms) | Samples: 2

**Called by:**
- `advance` (93)

**Calls:**
- `turnArms` (71)
- `turnArms` (10)
- `turnArms` (4)
- `turnArms` (4)
- `turnArms` (2)

### `lastWalkthrough`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/walkthroughModel.ts:159` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `shapeTurn` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2867` | Self: 0.0% (2.4ms) | Total: 0.0% (3.6ms) | Samples: 2

**Called by:**
- `notedLiveShape` (2)
- `shapedTurn` (1)

**Calls:**
- `editsCard` (1)

### `commandsFromUpdate`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/slashCommands.ts` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:305` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `reduceEvent` (1)
- `reduceEvent` (1)

### `promptRoot`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:18130` | Self: 0.0% (2.4ms) | Total: 0.0% (4.6ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)
- `reduceEvent` (2)

**Calls:**
- `/~resume-\d+$/` (2)

### `firstDateUnchanged`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `turnViewFrom` (1)
- `turnViewFrom` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:728` | Self: 0.0% (2.3ms) | Total: 0.0% (4.7ms) | Samples: 2

**Called by:**
- `advance` (4)

**Calls:**
- `filter` (2)

### `startedTasks`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:18` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `shapeTurn` (2)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:331` | Self: 0.0% (2.3ms) | Total: 0.3% (61.4ms) | Samples: 2

**Called by:**
- `reduceEvent` (42)
- `reduceEvent` (6)
- `reduceEvent` (4)
- `reduceEvent` (3)
- `reduceEvent` (1)

**Calls:**
- `keepOrdered` (15)
- `keepOrdered` (14)
- `keepOrdered` (12)
- `keepOrdered` (6)
- `keepOrdered` (6)
- `keepOrdered` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2724` | Self: 0.0% (2.3ms) | Total: 0.0% (3.3ms) | Samples: 2

**Called by:**
- `notedLiveShape` (2)
- `shapedTurn` (1)

**Calls:**
- `copyDataProperties` (1)

### `subagentsLeft`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1411` | Self: 0.0% (2.3ms) | Total: 0.0% (3.5ms) | Samples: 2

**Called by:**
- `turnViewFrom` (3)

**Calls:**
- `get` (1)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:267` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `(anonymous)` (2)

### `noteNotRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:129` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `reduceRun` (2)

### `lateSteersLast`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1823` | Self: 0.0% (2.3ms) | Total: 0.0% (3.4ms) | Samples: 2

**Called by:**
- `shapedTurn` (3)

**Calls:**
- `findIndex` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1461` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `turnWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:142` | Self: 0.0% (2.3ms) | Total: 0.0% (3.5ms) | Samples: 2

**Called by:**
- `shapeTurn` (3)

**Calls:**
- `isDraftCall` (1)

### `listGrouped`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/needsYou/asks.ts:110` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `emitNow` (2)

### `gridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1903` | Self: 0.0% (2.3ms) | Total: 0.0% (7.6ms) | Samples: 2

**Called by:**
- `layoutConversation` (7)

**Calls:**
- `opensBackgroundTurn` (4)
- `opensBackgroundTurn` (1)

### `runIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:126` | Self: 0.0% (2.3ms) | Total: 0.7% (143.7ms) | Samples: 2

**Called by:**
- `reduceRun` (104)
- `agentRun` (27)

**Calls:**
- `simpleCommands` (104)
- `simpleCommands` (10)
- `simpleCommands` (4)
- `simpleCommands` (3)
- `simpleCommands` (3)
- `simpleCommands` (3)
- `simpleCommands` (1)
- `simpleCommands` (1)

### `shownAgentNames`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1997` | Self: 0.0% (2.3ms) | Total: 0.0% (15.1ms) | Samples: 2

**Called by:**
- `shapeTurn` (13)

**Calls:**
- `flatMap` (6)
- `flatIntoArrayWithCallback` (5)

### `withSubagentLines`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:448` | Self: 0.0% (2.3ms) | Total: 0.5% (116.5ms) | Samples: 2

**Called by:**
- `advance` (107)

**Calls:**
- `read` (38)
- `read` (25)
- `read` (14)
- `read` (11)
- `read` (7)
- `read` (3)
- `read` (3)
- `read` (2)
- `read` (1)
- `read` (1)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:506` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10059` | Self: 0.0% (2.3ms) | Total: 0.0% (5.9ms) | Samples: 2

**Called by:**
- `reduce` (5)

**Calls:**
- `subagentsLeft` (2)
- `subagentsLeft` (1)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:349` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `(module)` (2)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11756` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `emitNow` (2)

### `settleOptimisticPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/queue.ts:547` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `isEditCard`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2770` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `rowGridMark` (2)

### `toolDiffs`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `mergeToolItem` (2)

### `has`
`[native code]` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `reduceEvent` (1)
- `delete` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10813` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `reduce` (2)

### `isTurnPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:885` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `advance` (2)

### `observeWorking`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `emitNow` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3009` | Self: 0.0% (2.3ms) | Total: 0.0% (3.5ms) | Samples: 2

**Called by:**
- `shapedTurn` (3)

**Calls:**
- `at` (1)

### `markBackgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11153` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:260` | Self: 0.0% (2.2ms) | Total: 0.0% (4.7ms) | Samples: 2

**Called by:**
- `prefixFlatMap` (4)

**Calls:**
- `(anonymous)` (2)

### `wallSpan`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `turnClock` (2)

### `copyLayoutRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4085` | Self: 0.0% (2.2ms) | Total: 1.1% (226.6ms) | Samples: 2

**Called by:**
- `freshLayoutArrays` (206)

**Calls:**
- `set` (165)
- `subarray` (39)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5018` | Self: 0.0% (2.2ms) | Total: 0.0% (6.7ms) | Samples: 2

**Called by:**
- `every` (6)

**Calls:**
- `/^(?:(?:let me\|i['\u2019]ll\|i will) (?:check\|read\|look\|inspect\|search\|run\|test\|review\|verify\|wait)\|(?:i['\u2019]m \|i am )?(?:checking\|reading\|looking\|inspecting\|searching\|running\|testing\|reviewing\|verifying\|waiting))\b/i` (4)

### `freshLayoutArrays`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4075` | Self: 0.0% (2.2ms) | Total: 4.7% (944.6ms) | Samples: 2

**Called by:**
- `layoutConversation` (853)

**Calls:**
- `copyLayoutRows` (306)
- `copyLayoutRows` (251)
- `copyLayoutRows` (206)
- `copyLayoutRows` (86)
- `copyLayoutRows` (2)

### `notedLiveShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3673` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `codexRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4927` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `shapeAs` (2)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:724` | Self: 0.0% (2.2ms) | Total: 0.6% (127.2ms) | Samples: 2

**Called by:**
- `advance` (114)

**Calls:**
- `slice` (112)

### `hiddenInBackground`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `staysOut`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3405` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `out` (2)

### `noteChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:465` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `set` (2)

### `codexRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4930` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `shapeAs` (2)

### `nativeBefore`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:17297` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `emitNow` (2)

### `runIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:127` | Self: 0.0% (2.2ms) | Total: 0.0% (18.6ms) | Samples: 2

**Called by:**
- `reduceRun` (13)
- `agentRun` (4)

**Calls:**
- `unwrap` (6)
- `unwrap` (5)
- `unwrap` (2)
- `withoutAssignments` (1)
- `unwrap` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5014` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `every` (2)

### `split`
`[native code]` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `isWorkNarration` (1)
- `noticeBody` (1)

### `imagesFromContent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:307` | Self: 0.0% (2.2ms) | Total: 0.0% (4.4ms) | Samples: 2

**Called by:**
- `mergeToolItem` (4)

**Calls:**
- `forEach` (1)
- `visit` (1)

### `record`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/composerStatusModel.ts:162` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `readComposerStatus` (2)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:275` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `transcriptLineRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:45` | Self: 0.0% (2.2ms) | Total: 0.0% (11.5ms) | Samples: 2

**Called by:**
- `layoutConversation` (11)

**Calls:**
- `rowAirLook` (9)

### `emit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11609` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `seekReplay` (2)

### `liveWait`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4641` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `codexLiveTurn` (2)

### `stopSeesTurnOpen`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9372` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `senderProven`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:335` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `incomingPrompt` (2)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:211` | Self: 0.0% (2.2ms) | Total: 0.0% (4.7ms) | Samples: 2

**Called by:**
- `reduceEvent` (4)

**Calls:**
- `copyDataProperties` (2)

### `lastWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:147` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `shapeTurn` (2)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4858` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `shapeLiveRows` (2)

### `endedBackgroundTurns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3260` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:289` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `turnCopyParts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:41` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `shapeTurn` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11961` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `emit` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3012` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:181` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10288` | Self: 0.0% (2.2ms) | Total: 0.0% (7.8ms) | Samples: 2

**Called by:**
- `reduce` (7)

**Calls:**
- `stopSeesTurnOpen` (3)
- `stopSeesTurnOpen` (2)

### `readMember`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `member` (2)

### `pasteRanges`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/promptCollapse.ts:93` | Self: 0.0% (2.2ms) | Total: 0.0% (3.4ms) | Samples: 2

**Called by:**
- `reduceEvent` (3)

**Calls:**
- `isArray` (1)

### `/~resume-\d+$/`
`[native code]` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `promptRoot` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11021` | Self: 0.0% (2.1ms) | Total: 0.1% (20.0ms) | Samples: 2

**Called by:**
- `reduce` (18)

**Calls:**
- `some` (16)

### `isIncomingLine`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `isIncomingRunLine` (2)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:446` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `incomingPrompt` (2)

### `withoutReadWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `shapeLiveTurn` (2)

### `dropOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:604` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `delete` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2961` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `notedLiveShape` (1)
- `shapedTurn` (1)

### `list`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:20` | Self: 0.0% (2.1ms) | Total: 0.0% (3.4ms) | Samples: 2

**Called by:**
- `shellCommands` (3)

**Calls:**
- `includes` (1)

### `githubConnectNeed`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/githubConnect.ts:184` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `shapeTurn` (2)

### `with`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:56` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `nextSeq` (2)

### `copyLayoutRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `freshLayoutArrays` (2)

### `hidesEveryCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:30` | Self: 0.0% (2.1ms) | Total: 0.2% (52.3ms) | Samples: 2

**Called by:**
- `(anonymous)` (18)
- `shows` (14)
- `drawsNothing` (11)
- `prevDrawnRow` (2)
- `layoutConversation` (1)

**Calls:**
- `visibleToolItems` (40)
- `visibleToolItems` (4)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:982` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `advance` (2)

### `dropOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:605` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `delete` (2)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4570` | Self: 0.0% (2.1ms) | Total: 0.0% (11.7ms) | Samples: 2

**Called by:**
- `codexLiveTurn` (9)
- `codexLiveTurn` (2)

**Calls:**
- `note` (9)

### `shapeAs`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3942` | Self: 0.0% (2.1ms) | Total: 0.2% (51.2ms) | Samples: 2

**Called by:**
- `shapeLiveRows` (46)

**Calls:**
- `codexRuns` (28)
- `codexRuns` (6)
- `codexRuns` (6)
- `codexRuns` (2)
- `codexRuns` (2)

### `turnChangedFiles`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:366` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `shapeTurn` (2)

### `callText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:133` | Self: 0.0% (2.1ms) | Total: 0.0% (3.4ms) | Samples: 2

**Called by:**
- `pullRequestSourceCommand` (3)

**Calls:**
- `/(^\|[ \t;&\|])#.*$/gm` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10891` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `reduce` (2)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:173` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2590` | Self: 0.0% (2.1ms) | Total: 0.2% (52.0ms) | Samples: 2

**Called by:**
- `notedLiveShape` (38)
- `shapedTurn` (9)

**Calls:**
- `startedTasks` (40)
- `startedTasks` (2)
- `startedTasks` (1)
- `startedTasks` (1)
- `startedTasks` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3978` | Self: 0.0% (2.1ms) | Total: 0.0% (3.2ms) | Samples: 2

**Called by:**
- `shapeLiveTurn` (3)

**Calls:**
- `compactedSteer` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4328` | Self: 0.0% (2.1ms) | Total: 0.0% (3.4ms) | Samples: 2

**Called by:**
- `advance` (3)

**Calls:**
- `heightAt` (1)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:507` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11723` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `emitNow` (2)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3937` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `shapeLiveTurn` (2)

### `readMcpCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:66` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `mcpCall` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `filter` (1)
- `prefixFlatMap` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2963` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `headsOwnTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4459` | Self: 0.0% (2.1ms) | Total: 0.0% (8.5ms) | Samples: 2

**Called by:**
- `shapeTurn` (5)
- `livesUnderHeader` (3)

**Calls:**
- `compactPrompt` (5)
- `compactPrompt` (1)

### `noteNotRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:127` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `reduceRun` (1)
- `reduceRun` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10726` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `reduce` (2)

### `idleCompactingLine`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `fromAgent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `incomingPrompt` (2)

### `settleCompactions`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11444` | Self: 0.0% (2.1ms) | Total: 0.4% (83.1ms) | Samples: 2

**Called by:**
- `reduceEvent` (56)
- `reduceEvent` (19)

**Calls:**
- `compactionRows` (37)
- `compactionRows` (33)
- `compactionRows` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10680` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `reduce` (2)

### `wokenUnderFooter`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1963` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `gridMark` (2)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:725` | Self: 0.0% (2.0ms) | Total: 0.9% (190.5ms) | Samples: 2

**Called by:**
- `advance` (170)

**Calls:**
- `slice` (168)

### `cliHost`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:295` | Self: 0.0% (2.0ms) | Total: 0.0% (3.0ms) | Samples: 2

**Called by:**
- `reduceEvent` (3)

**Calls:**
- `exec` (1)

### `notedLiveShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3671` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4351` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `advance` (2)

### `settleNextSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1144` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:99` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `turnViewFrom` (1)
- `shapeTurn` (1)

### `finish`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `layoutConversation` (2)

### `turnCopyParts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:27` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `shapeTurn` (2)

### `pullRequestSourceCommand`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:136` | Self: 0.0% (2.0ms) | Total: 0.4% (96.6ms) | Samples: 2

**Called by:**
- `toolFindings` (90)

**Calls:**
- `shellCommands` (41)
- `shellCommands` (22)
- `callText` (8)
- `callText` (7)
- `shellCommands` (4)
- `callText` (3)
- `callText` (2)
- `callText` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11029` | Self: 0.0% (2.0ms) | Total: 0.0% (14.1ms) | Samples: 2

**Called by:**
- `reduce` (13)

**Calls:**
- `filter` (11)

### `gapScaleOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/transcriptLook.ts` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `layoutConversation` (2)

### `freshLayoutArrays`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `layoutConversation` (2)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:348` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `(module)` (2)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10714` | Self: 0.0% (2.0ms) | Total: 0.0% (7.4ms) | Samples: 2

**Called by:**
- `reduce` (7)

**Calls:**
- `set` (2)
- `set` (1)
- `set` (1)
- `set` (1)

### `foldsInOrder`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5197` | Self: 0.0% (2.0ms) | Total: 0.0% (11.1ms) | Samples: 2

**Called by:**
- `shapedTurn` (7)
- `shapeTurn` (2)
- `steeredLiveTurn` (1)

**Calls:**
- `experimentArm` (6)
- `experimentArm` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2992` | Self: 0.0% (2.0ms) | Total: 0.0% (8.7ms) | Samples: 2

**Called by:**
- `notedLiveShape` (4)
- `shapedTurn` (4)

**Calls:**
- `backgroundFooters` (4)
- `withTailAnswers` (1)
- `withTailAnswers` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2531` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `isVisiblyEmptyMessage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:36` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `(anonymous)` (1)
- `ownSteerIn` (1)

### `gridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1902` | Self: 0.0% (2.0ms) | Total: 0.5% (113.7ms) | Samples: 2

**Called by:**
- `layoutConversation` (104)

**Calls:**
- `rowGridMark` (52)
- `rowGridMark` (21)
- `rowMark` (14)
- `rowMark` (5)
- `rowGridMark` (3)
- `rowGridMark` (3)
- `rowGridMark` (2)
- `rowGridMark` (1)
- `rowGridMark` (1)

### `isWorkNarration`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5007` | Self: 0.0% (2.0ms) | Total: 0.0% (2.9ms) | Samples: 2

**Called by:**
- `isTakeaway` (3)

**Calls:**
- `/\.{3,}\|\u2026/g` (1)

### `keptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `prefixFlatMap` (1)
- `turnViewFrom` (1)

### `backgroundTask`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:96` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `headsIncomingTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `gridMark` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2546` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4408` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `shapeLiveRows` (2)

### `seekReplay`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2251` | Self: 0.0% (1.9ms) | Total: 16.3% (3.24s) | Samples: 2

**Called by:**
- `advance` (2933)

**Calls:**
- `emit` (2912)
- `emit` (17)
- `emit` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:249` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `sort` (2)

### `hatSaysEnd`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:144` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `some` (2)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1453` | Self: 0.0% (1.9ms) | Total: 0.1% (27.6ms) | Samples: 2

**Called by:**
- `turnViewFrom` (25)

**Calls:**
- `answeringPerson` (14)
- `harnessIntoStretches` (4)
- `answeringPerson` (2)
- `answeringPerson` (1)
- `harnessIntoStretches` (1)
- `harnessIntoStretches` (1)

### `livesUnderHeader`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `shapeLiveRows` (2)

### `isAnswer`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `turnViewFrom` (1)
- `isReply` (1)

### `footerEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2960` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `rowEdge` (2)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:387` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `taskGoal`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/goal.ts:65` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `publishedSummary` (2)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:292` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11946` | Self: 0.0% (1.9ms) | Total: 0.0% (6.0ms) | Samples: 2

**Called by:**
- `emit` (6)

**Calls:**
- `copyDataProperties` (4)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:650` | Self: 0.0% (1.9ms) | Total: 1.1% (224.8ms) | Samples: 2

**Called by:**
- `advance` (203)

**Calls:**
- `retainVisibleReplies` (55)
- `retainVisibleReplies` (25)
- `retainVisibleReplies` (21)
- `retainVisibleReplies` (20)
- `retainVisibleReplies` (17)
- `retainVisibleReplies` (11)
- `retainVisibleReplies` (11)
- `retainVisibleReplies` (8)
- `retainVisibleReplies` (8)
- `retainVisibleReplies` (6)
- `retainVisibleReplies` (5)
- `retainVisibleReplies` (4)
- `retainVisibleReplies` (4)
- `retainVisibleReplies` (2)
- `retainVisibleReplies` (2)
- `retainVisibleReplies` (2)

### `workKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3352` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `shapeTurn` (2)

### `readCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/renderCall.ts:52` | Self: 0.0% (1.8ms) | Total: 0.0% (2.9ms) | Samples: 2

**Called by:**
- `renderCall` (3)

**Calls:**
- `/(?:^\|[_./:\s])(?:html_)?render(?:\s*\([^)]*\))?$/i` (1)

### `end`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts` | Self: 0.0% (1.8ms) | Total: 0.0% (1.8ms) | Samples: 2

**Called by:**
- `simpleCommands` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12025` | Self: 0.0% (1.8ms) | Total: 0.0% (1.8ms) | Samples: 2

**Called by:**
- `emit` (2)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:563` | Self: 0.0% (1.8ms) | Total: 0.0% (1.8ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1445` | Self: 0.0% (1.8ms) | Total: 0.0% (1.8ms) | Samples: 2

**Called by:**
- `filter` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10765` | Self: 0.0% (1.8ms) | Total: 0.0% (8.9ms) | Samples: 2

**Called by:**
- `reduce` (8)

**Calls:**
- `performIteration` (3)
- `find` (3)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11983` | Self: 0.0% (1.8ms) | Total: 0.0% (4.2ms) | Samples: 2

**Called by:**
- `emit` (4)

**Calls:**
- `copyDataProperties` (2)

### `parseJSON`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:584` | Self: 0.0% (1.8ms) | Total: 0.1% (29.8ms) | Samples: 2

**Called by:**
- `readMcpCall` (27)

**Calls:**
- `parse` (25)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2310` | Self: 0.0% (1.8ms) | Total: 0.0% (1.8ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:207` | Self: 0.0% (1.3ms) | Total: 0.2% (42.1ms) | Samples: 1

**Called by:**
- `withSubagentLines` (25)
- `turnViewFrom` (12)

**Calls:**
- `prefixFlatMap` (15)
- `prefixFlatMap` (14)
- `prefixFlatMap` (5)
- `prefixFlatMap` (1)
- `prefixFlatMap` (1)

### `isCompletedPlumbingTool`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/hiddenTools.ts:25` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `turnFoldStyle`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:69` | Self: 0.0% (1.3ms) | Total: 0.3% (77.7ms) | Samples: 1

**Called by:**
- `turnArms` (34)
- `steeredLiveTurn` (19)
- `shapeTurn` (13)
- `shapeTurn` (2)

**Calls:**
- `agentKey` (67)

### `heightAt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4337` | Self: 0.0% (1.3ms) | Total: 0.0% (2.5ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (2)

**Calls:**
- `liveShellLabel` (1)

### `inputPath`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:62` | Self: 0.0% (1.3ms) | Total: 0.0% (3.6ms) | Samples: 1

**Called by:**
- `mergeToolItem` (3)

**Calls:**
- `canonicalOf` (1)
- `canonicalOf` (1)

### `citeBackground`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `shapeLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3796` | Self: 0.0% (1.3ms) | Total: 0.0% (9.8ms) | Samples: 1

**Called by:**
- `liveTurn` (9)

**Calls:**
- `liveWrapUp` (6)
- `liveWrapUp` (1)
- `liveWrapUp` (1)

### `isVisiblyEmptyMessage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:61` | Self: 0.0% (1.3ms) | Total: 0.3% (72.7ms) | Samples: 1

**Called by:**
- `retainVisibleReplies` (11)
- `continuationStart` (11)
- `shapedTurn` (11)
- `answeringPerson` (7)
- `retainVisibleReplies` (6)
- `(anonymous)` (5)
- `(anonymous)` (4)
- `shapedTurn` (4)
- `withoutDrafts` (3)
- `shapeLiveRows` (1)
- `turnClock` (1)
- `repliesInFold` (1)
- `(anonymous)` (1)
- `ownSteerIn` (1)

**Calls:**
- `isBareAgentText` (55)
- `isVisiblyEmptyText` (8)
- `isVisiblyEmptyText` (3)

### `/^\[from ([^\]\n]{1,110})\]\s+(\S[\s\S]*)$/`
`[native code]` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `exec` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:981` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `advance` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:767` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `advance` (1)

### `offerResult`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:58` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `steerDialogueIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5063` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `codexRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4973` | Self: 0.0% (1.3ms) | Total: 0.1% (31.3ms) | Samples: 1

**Called by:**
- `shapeAs` (28)

**Calls:**
- `shape` (23)
- `shape` (4)

### `tailMidTurnShown`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `turnChangedFiles`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:397` | Self: 0.0% (1.2ms) | Total: 0.0% (2.3ms) | Samples: 1

**Called by:**
- `shapeTurn` (2)

**Calls:**
- `performIteration` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10947` | Self: 0.0% (1.2ms) | Total: 0.2% (54.7ms) | Samples: 1

**Called by:**
- `reduce` (49)

**Calls:**
- `set` (19)
- `set` (12)
- `set` (6)
- `set` (4)
- `set` (2)
- `set` (2)
- `set` (1)
- `set` (1)
- `set` (1)

### `turnClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4188` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `tailGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `namedFirst`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:909` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `agentSigned` (1)

### `isStatusRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2748` | Self: 0.0% (1.2ms) | Total: 0.0% (2.3ms) | Samples: 1

**Called by:**
- `isLiveStep` (1)
- `rowGridMark` (1)

**Calls:**
- `isStatusKind` (1)

### `backgroundTask`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:101` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4832` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `flatIntoArrayWithCallback` (1)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:259` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `withTailAnswers`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `mcpCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:56` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `subsessionCall` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2922` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2571` | Self: 0.0% (1.2ms) | Total: 0.1% (25.6ms) | Samples: 1

**Called by:**
- `notedLiveShape` (12)
- `shapedTurn` (11)

**Calls:**
- `filter` (22)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11894` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `emit` (1)

### `unwrap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:156` | Self: 0.0% (1.2ms) | Total: 0.0% (6.9ms) | Samples: 1

**Called by:**
- `runIn` (6)

**Calls:**
- `base` (5)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:864` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `advance` (1)

### `backgroundTask`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:73` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2930` | Self: 0.0% (1.2ms) | Total: 0.0% (7.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (4)
- `notedLiveShape` (2)

**Calls:**
- `copyDataProperties` (5)

### `record`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:112` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `tool` (1)

### `noticeOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `appendLaneNotice` (1)

### `turnEnd`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `longRun` (1)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:196` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `cachedToolFindings` (1)

### `/(^\|[ \t;&\|])#.*$/gm`
`[native code]` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `callText` (1)

### `shapeLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3799` | Self: 0.0% (1.2ms) | Total: 3.1% (617.8ms) | Samples: 1

**Called by:**
- `liveTurn` (555)

**Calls:**
- `shapeLiveRows` (311)
- `shapeLiveRows` (99)
- `shapeLiveRows` (35)
- `shapeLiveRows` (22)
- `shapeLiveRows` (22)
- `shapeLiveRows` (18)
- `shapeLiveRows` (15)
- `shapeLiveRows` (11)
- `shapeLiveRows` (6)
- `shapeLiveRows` (6)
- `shapeLiveRows` (3)
- `shapeLiveRows` (2)
- `shapeLiveRows` (2)
- `shapeLiveRows` (1)
- `shapeLiveRows` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10350` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `offersShown`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/offer/offersShown.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `mcpCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:43` | Self: 0.0% (1.2ms) | Total: 0.0% (8.1ms) | Samples: 1

**Called by:**
- `subsessionCall` (7)

**Calls:**
- `get` (6)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1999` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `flatIntoArrayWithCallback` (1)

### `repliesIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2070` | Self: 0.0% (1.2ms) | Total: 0.0% (8.5ms) | Samples: 1

**Called by:**
- `shapeTurn` (8)

**Calls:**
- `some` (6)
- `isWork` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10279` | Self: 0.0% (1.2ms) | Total: 0.0% (2.5ms) | Samples: 1

**Called by:**
- `reduce` (2)

**Calls:**
- `promptEndsBackground` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2551` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `some` (1)

### `placeSince`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:5280` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4203` | Self: 0.0% (1.2ms) | Total: 0.0% (13.4ms) | Samples: 1

**Called by:**
- `findIndex` (12)

**Calls:**
- `isFinalAnswer` (11)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1516` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:695` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `advance` (1)

### `prompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:135` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `longRun` (1)

### `(module)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2867` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

### `tool`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:488` | Self: 0.0% (1.2ms) | Total: 0.0% (2.3ms) | Samples: 1

**Called by:**
- `longRun` (2)

**Calls:**
- `copyDataProperties` (1)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:350` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `(module)` (1)

### `followWindow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts:69` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `currentLanguage` (1)

### `memberOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:171` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `foldBackgroundRuns` (1)

### `isSystemSender`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:62` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `provenanceNotice` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4402` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `livesUnderHeader`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4165` | Self: 0.0% (1.2ms) | Total: 0.0% (16.2ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (14)

**Calls:**
- `ownSteerIn` (10)
- `headsOwnTurn` (3)

### `isWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/wrapUp.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `liveWrapUp` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1406` | Self: 0.0% (1.2ms) | Total: 0.0% (6.1ms) | Samples: 1

**Called by:**
- `filter` (5)

**Calls:**
- `hiddenInBackground` (4)

### `reduceLiveState`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `endsWith`
`[native code]` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:333` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `(module)` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4583` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `sort` (1)

### `at`
`[native code]` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:392` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `runIn` (1)

### `think`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `liveClock` (1)

### `lex`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:499` | Self: 0.0% (1.2ms) | Total: 0.1% (26.0ms) | Samples: 1

**Called by:**
- `simpleCommands` (23)

**Calls:**
- `find` (22)

### `test`
`[native code]` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `lex` (1)

### `hidesEveryCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shows` (1)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:352` | Self: 0.0% (1.2ms) | Total: 0.0% (7.2ms) | Samples: 1

**Called by:**
- `set` (6)

**Calls:**
- `ownsSlot` (5)

### `isWorkNarration`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5006` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `isTakeaway` (1)

### `staysOut`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3440` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `out` (1)

### `toolDiffs`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:20` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `mergeToolItem` (1)

### `lineCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4678` | Self: 0.0% (1.2ms) | Total: 0.0% (4.5ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (4)

**Calls:**
- `runningCall` (2)
- `runningCall` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2543` | Self: 0.0% (1.2ms) | Total: 0.0% (2.3ms) | Samples: 1

**Called by:**
- `shapedTurn` (2)

**Calls:**
- `experimentArm` (1)

### `laneNotice`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneReport.ts:308` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `noticeOf` (1)

### `visit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:29` | Self: 0.0% (1.2ms) | Total: 0.0% (11.1ms) | Samples: 1

**Called by:**
- `layoutConversation` (10)

**Calls:**
- `hasMessage` (9)

### `turnChangedFiles`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:371` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `appendThought`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:317` | Self: 0.0% (1.2ms) | Total: 0.0% (15.4ms) | Samples: 1

**Called by:**
- `reduceEvent` (14)

**Calls:**
- `cloneObject` (7)
- `copyDataProperties` (6)

### `foldedBackgroundIds`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts:174` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4578` | Self: 0.0% (1.2ms) | Total: 0.0% (13.2ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (12)

**Calls:**
- `note` (11)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9925` | Self: 0.0% (1.2ms) | Total: 0.0% (8.5ms) | Samples: 1

**Called by:**
- `reduce` (8)

**Calls:**
- `some` (7)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:800` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `some` (1)

### `nextStepAsk`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/nextStepAsk.ts:80` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `supersededFooters`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3564` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `word`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/senderIdentity.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `senderRecord` (1)

### `liveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3604` | Self: 0.0% (1.2ms) | Total: 3.6% (714.1ms) | Samples: 1

**Called by:**
- `notedLiveShape` (641)

**Calls:**
- `shapeLiveTurn` (555)
- `shapeLiveTurn` (52)
- `shapeLiveTurn` (12)
- `shapeLiveTurn` (9)
- `shapeLiveTurn` (8)
- `shapeLiveTurn` (4)

### `isLiveLine`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1881` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `isLiveStep` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:152` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `createSimulation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `(module)` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10012` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `reduceLiveState`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9073` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4286` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `emit` (1)

### `isDraftCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/toolGroups.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `turnWork` (1)

### `statusEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2808` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `rowEdge` (1)

### `toLowerCase`
`[native code]` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `summaryExtraFolders`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/extraFolders.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `publishedSummary` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:172` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `steerDialogueIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5067` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `endAssistantSegment`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11599` | Self: 0.0% (1.2ms) | Total: 0.0% (15.8ms) | Samples: 1

**Called by:**
- `pauseAssistantSegment` (10)
- `reduceEvent` (4)

**Calls:**
- `set` (5)
- `set` (3)
- `set` (2)
- `set` (1)
- `cloneObject` (1)
- `set` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2879` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `notedLiveShape` (1)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:917` | Self: 0.0% (1.2ms) | Total: 0.2% (39.7ms) | Samples: 1

**Called by:**
- `emitNow` (37)

**Calls:**
- `markOneRowChange` (15)
- `markOneRowChange` (8)
- `markOneRowChange` (8)
- `markOneRowChange` (4)
- `markOneRowChange` (1)

### `keptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:100` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `prefixFlatMap` (1)

### `shapeLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3788` | Self: 0.0% (1.2ms) | Total: 0.0% (13.9ms) | Samples: 1

**Called by:**
- `liveTurn` (12)

**Calls:**
- `withoutReadWork` (9)
- `withoutReadWork` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `some` (1)

### `bgDoneNotice`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/bgDoneNotice.ts:21` | Self: 0.0% (1.2ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (2)

**Calls:**
- `text` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4380` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `advance` (1)

### `reduceAgentPair`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentPairs.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `splitsFold`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1904` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `startsFold` (1)

### `repliesInFold`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1919` | Self: 0.0% (1.2ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `some` (2)

**Calls:**
- `isVisiblyEmptyMessage` (1)

### `usageStatsOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/usageStats.ts:57` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `sameUsageStats` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4195` | Self: 0.0% (1.2ms) | Total: 0.0% (3.2ms) | Samples: 1

**Called by:**
- `advance` (3)

**Calls:**
- `gapScaleOf` (2)

### `background`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:521` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `longRun` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2935` | Self: 0.0% (1.2ms) | Total: 0.0% (4.4ms) | Samples: 1

**Called by:**
- `notedLiveShape` (4)

**Calls:**
- `copyDataProperties` (3)

### `answerAt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1797` | Self: 0.0% (1.2ms) | Total: 0.0% (3.2ms) | Samples: 1

**Called by:**
- `foldSegments` (3)

**Calls:**
- `some` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2574` | Self: 0.0% (1.2ms) | Total: 0.0% (19.7ms) | Samples: 1

**Called by:**
- `shapedTurn` (11)
- `notedLiveShape` (7)

**Calls:**
- `flatMap` (8)
- `filter` (6)
- `flatIntoArrayWithCallback` (2)
- `push` (1)

### `unsentTaken`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `supersededFooters`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3523` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `hasTimestamp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `showsTimestamp` (1)

### `list`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:12` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shellCommands` (1)

### `isTurnPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:883` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `createSimulation` (1)

### `turnCopyParts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:37` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `receivedAgentMessages`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:192` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `withSubagentLines` (1)

### `subagentsLeft`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1361` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4300` | Self: 0.0% (1.1ms) | Total: 0.0% (14.4ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (13)

**Calls:**
- `liveLineFrame` (12)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2919` | Self: 0.0% (1.1ms) | Total: 0.0% (4.4ms) | Samples: 1

**Called by:**
- `shapedTurn` (4)

**Calls:**
- `cloneObject` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10671` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `continuationStart`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4252` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `turnClock` (1)

### `editsCard`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3382` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4860` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `turnClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4223` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `recordedAgentText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:300` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `noteChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:468` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `set` (1)

### `commandSaid`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/commandActions.ts:1283` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `liveWait` (1)

### `isInteger`
`[native code]` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `backgroundTask` (1)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `shows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `some` (1)

### `visit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `imagesFromContent` (1)

### `turnClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4218` | Self: 0.0% (1.1ms) | Total: 0.0% (19.0ms) | Samples: 1

**Called by:**
- `shapeTurn` (17)

**Calls:**
- `wallSpan` (14)
- `wallSpan` (2)

### `unwrap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:159` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `runIn` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10576` | Self: 0.0% (1.1ms) | Total: 0.0% (2.3ms) | Samples: 1

**Called by:**
- `reduce` (2)

**Calls:**
- `stoppingOpens` (1)

### `copyLayoutRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4083` | Self: 0.0% (1.1ms) | Total: 0.4% (96.0ms) | Samples: 1

**Called by:**
- `freshLayoutArrays` (86)

**Calls:**
- `subarray` (51)
- `set` (34)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4441` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `advance` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `advance` (1)

### `settingArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/hostSettings.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `experimentArm` (1)

### `list`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shellCommands` (1)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:634` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `incomingPrompt` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2663` | Self: 0.0% (1.1ms) | Total: 0.0% (7.4ms) | Samples: 1

**Called by:**
- `shapedTurn` (5)
- `notedLiveShape` (2)

**Calls:**
- `headsOwnTurn` (5)
- `headsOwnTurn` (1)

### `canonicalOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `inputPath` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:647` | Self: 0.0% (1.1ms) | Total: 0.0% (4.7ms) | Samples: 1

**Called by:**
- `advance` (4)

**Calls:**
- `firstDateUnchanged` (2)
- `firstDateUnchanged` (1)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:323` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1554` | Self: 0.0% (1.1ms) | Total: 0.1% (25.1ms) | Samples: 1

**Called by:**
- `turnViewFrom` (22)

**Calls:**
- `cutLongRuns` (19)
- `afterSends` (1)
- `afterSends` (1)

### `wokenUnderFooter`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `gridMark` (1)

### `recordedPromptParts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/inlinePrompt.ts:181` | Self: 0.0% (1.1ms) | Total: 0.0% (2.4ms) | Samples: 1

**Called by:**
- `reduceEvent` (2)

**Calls:**
- `isArray` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2934` | Self: 0.0% (1.1ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `notedLiveShape` (1)
- `shapedTurn` (1)

**Calls:**
- `copyDataProperties` (1)

### `sameShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `steadyRows` (1)

### `latestRunSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4906` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `liveFoldHidesWork` (1)

### `outside`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2766` | Self: 0.0% (1.1ms) | Total: 0.1% (31.4ms) | Samples: 1

**Called by:**
- `shapeTurn` (27)
- `shapeTurn` (2)

**Calls:**
- `flatMap` (28)

### `canonicalOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:48` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `inputPath` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2944` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `notedLiveShape` (1)

### `noteKeptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:38` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `sorted` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4376` | Self: 0.0% (1.1ms) | Total: 0.0% (6.2ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (5)

**Calls:**
- `foregroundAgents` (4)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1505` | Self: 0.0% (1.1ms) | Total: 0.2% (43.9ms) | Samples: 1

**Called by:**
- `turnViewFrom` (39)

**Calls:**
- `foldMessageRuns` (20)
- `foldMessageRuns` (7)
- `foldMessageRuns` (6)
- `foldMessageRuns` (4)
- `foldMessageRuns` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10729` | Self: 0.0% (1.1ms) | Total: 0.0% (5.5ms) | Samples: 1

**Called by:**
- `reduce` (5)

**Calls:**
- `set` (2)
- `set` (1)
- `set` (1)

### `offerResult`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:60` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2215` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `sort` (1)

### `turnClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4211` | Self: 0.0% (1.1ms) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `shapeTurn` (2)

**Calls:**
- `isVisiblyEmptyMessage` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2214` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `filter` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10993` | Self: 0.0% (1.1ms) | Total: 0.0% (9.0ms) | Samples: 1

**Called by:**
- `reduce` (8)

**Calls:**
- `findIndex` (7)

### `isCodexSleep`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/hiddenTools.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `/(?<!<)<<-?[ \t]*(['"]?)([A-Za-z_]\w*)\1([^\n]*)\n[\s\S]*?\n[ \t]*\2(?=[ \t]*(?:\n\|$))/g`
`[native code]` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `callText` (1)

### `keptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:87` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `prefixFlatMap` (1)

### `markAgent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/perf.ts:452` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4361` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `reduceRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:495` | Self: 0.0% (1.1ms) | Total: 0.1% (23.7ms) | Samples: 1

**Called by:**
- `reduce` (21)

**Calls:**
- `noteNotRun` (17)
- `noteNotRun` (2)
- `noteNotRun` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4276` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `advance` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1504` | Self: 0.0% (1.1ms) | Total: 0.2% (46.9ms) | Samples: 1

**Called by:**
- `turnViewFrom` (43)

**Calls:**
- `foldBackgroundRuns` (24)
- `foldBackgroundRuns` (7)
- `foldBackgroundRuns` (5)
- `foldBackgroundRuns` (3)
- `foldBackgroundRuns` (2)
- `foldBackgroundRuns` (1)

### `usageLimitsOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/usageLimits.ts:22` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `publishedSummary` (1)

### `rowFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `pullRequestRowKey` (1)

### `foldedWithoutWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `resultTokenSplit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/tokenSplit.ts:77` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1998` | Self: 0.0% (1.1ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `flatIntoArrayWithCallback` (2)

**Calls:**
- `isSubagentGroup` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2719` | Self: 0.0% (1.1ms) | Total: 0.0% (4.3ms) | Samples: 1

**Called by:**
- `notedLiveShape` (4)

**Calls:**
- `copyDataProperties` (3)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3360` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `flatIntoArrayWithCallback` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11895` | Self: 0.0% (1.1ms) | Total: 13.1% (2.59s) | Samples: 1

**Called by:**
- `emit` (2346)

**Calls:**
- `sorted` (1905)
- `sorted` (290)
- `sorted` (69)
- `sorted` (37)
- `sorted` (12)
- `sorted` (7)
- `sorted` (7)
- `sorted` (6)
- `sorted` (5)
- `sorted` (4)
- `sorted` (3)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11753` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2434` | Self: 0.0% (1.1ms) | Total: 0.0% (3.5ms) | Samples: 1

**Called by:**
- `notedLiveShape` (2)
- `shapedTurn` (1)

**Calls:**
- `foldsInOrder` (2)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:952` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `advance` (1)

### `Uint8Array`
`[native code]` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `freshLayoutArrays` (1)

### `stoppingOpens`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `imagesFromContent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:299` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `mergeToolItem` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10667` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `appendLaneNotice`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:596` | Self: 0.0% (1.1ms) | Total: 0.0% (9.9ms) | Samples: 1

**Called by:**
- `turnViewFrom` (9)

**Calls:**
- `noticeOf` (5)
- `noticeOf` (2)
- `noticeOf` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2665` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `some` (1)

### `splice`
`[native code]` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `backgroundEnds` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9980` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `activityFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:394` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `rowFindings` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1969` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `map` (1)

### `liveWait`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4624` | Self: 0.0% (1.1ms) | Total: 0.0% (12.3ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (11)

**Calls:**
- `some` (10)

### `turnTotals`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11282` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `turnFoldStyle`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:71` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `turnArms` (1)

### `activityFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:403` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `rowFindings` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9959` | Self: 0.0% (1.1ms) | Total: 0.0% (4.4ms) | Samples: 1

**Called by:**
- `reduce` (4)

**Calls:**
- `citeBackground` (2)
- `citeBackground` (1)

### `workKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3336` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `some` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1398` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `entries`
`[native code]` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `performIteration` (1)

### `activityFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:405` | Self: 0.0% (1.1ms) | Total: 0.8% (175.4ms) | Samples: 1

**Called by:**
- `rowFindings` (161)

**Calls:**
- `cachedToolFindings` (160)

### `gridScale`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2570` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `some` (1)

### `stopSeesTurnOpen`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:699` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `advance` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2436` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `find` (1)

### `compactedSteer`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3999` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `headsIncomingTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1938` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `gridMark` (1)

### `senderRecord`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/senderIdentity.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `withSender` (1)

### `startedTasks`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:19` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2988` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `notedLiveShape` (1)

### `compactPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `headsOwnTurn` (1)

### `tailGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:392` | Self: 0.0% (1.1ms) | Total: 0.0% (6.6ms) | Samples: 1

**Called by:**
- `layoutConversation` (6)

**Calls:**
- `liveGapLook` (5)

### `isLastFooter`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `footerEdge` (1)

### `copyLayoutRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4086` | Self: 0.0% (1.1ms) | Total: 1.3% (275.9ms) | Samples: 1

**Called by:**
- `freshLayoutArrays` (251)

**Calls:**
- `set` (205)
- `subarray` (45)

### `/[.!?](?:\s+\|$)/`
`[native code]` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `isWorkNarration` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4873` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `some` (1)

### `isThought`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `every` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1405` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `umbrellaSteers`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5202` | Self: 0.0% (1.1ms) | Total: 0.0% (4.2ms) | Samples: 1

**Called by:**
- `steeredLiveTurn` (4)

**Calls:**
- `experimentArm` (3)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:948` | Self: 0.0% (1.1ms) | Total: 0.0% (3.4ms) | Samples: 1

**Called by:**
- `some` (3)

**Calls:**
- `isVisiblyEmptyMessage` (1)
- `isVisiblyEmptyMessage` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10953` | Self: 0.0% (1.1ms) | Total: 0.1% (26.2ms) | Samples: 1

**Called by:**
- `reduce` (24)

**Calls:**
- `appendThought` (14)
- `appendThought` (9)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:202` | Self: 0.0% (1.1ms) | Total: 0.1% (25.8ms) | Samples: 1

**Called by:**
- `filter` (23)

**Calls:**
- `isPullRequestCommand` (12)
- `isPullRequestCommand` (6)
- `isPullRequestCommand` (3)
- `isPullRequestCommand` (1)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:432` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `incomingPrompt` (1)

### `endsTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `createSimulation` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2637` | Self: 0.0% (1.1ms) | Total: 0.0% (16.3ms) | Samples: 1

**Called by:**
- `notedLiveShape` (8)
- `shapedTurn` (6)

**Calls:**
- `shownAgentNames` (13)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12015` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `emit` (1)

### `boxLength`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `(module)` (1)

### `drawsNothing`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11980` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `emit` (1)

### `isButtonFooter`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4268` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (1)

### `takeChangedProgress`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:91` | Self: 0.0% (1.1ms) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `emitNow` (2)

**Calls:**
- `clear` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2522` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:386` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `runIn` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11708` | Self: 0.0% (1.1ms) | Total: 0.0% (3.3ms) | Samples: 1

**Called by:**
- `emitNow` (3)

**Calls:**
- `readComposerStatus` (2)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11758` | Self: 0.0% (1.1ms) | Total: 0.0% (2.3ms) | Samples: 1

**Called by:**
- `emitNow` (2)

**Calls:**
- `copyDataProperties` (1)

### `prefixFlatMap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `read` (1)

### `isPullRequestCommand`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:148` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4577` | Self: 0.0% (1.1ms) | Total: 0.0% (8.2ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (8)

**Calls:**
- `note` (7)

### `resultTokenSplit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/tokenSplit.ts:84` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `end`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:380` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `simpleCommands` (1)

### `rowGridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2026` | Self: 0.0% (1.1ms) | Total: 0.0% (2.3ms) | Samples: 1

**Called by:**
- `gridMark` (2)

**Calls:**
- `isStatusRow` (1)

### `indexOf`
`[native code]` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `relayEnvelope` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1724` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `findIndex` (1)

### `isVisiblyEmptyText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `isReply` (1)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:627` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `incomingPrompt` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:31` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `filter` (1)

### `clearPlanScope`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/planScopeDriftStore.ts:75` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:998` | Self: 0.0% (1.0ms) | Total: 0.0% (12.6ms) | Samples: 1

**Called by:**
- `advance` (11)

**Calls:**
- `copyDataProperties` (10)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11139` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `isContinuationFooter`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `footerEdge` (1)

### `stringValue`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:6` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `callDescription` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4839` | Self: 0.0% (1.0ms) | Total: 0.0% (2.3ms) | Samples: 1

**Called by:**
- `flatIntoArrayWithCallback` (2)

**Calls:**
- `cloneObject` (1)

### `trim`
`[native code]` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `backgroundTask` (1)

### `answeringPerson`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `shellCommand`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `mergeToolItem` (1)

### `withoutReadWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3749` | Self: 0.0% (1.0ms) | Total: 0.0% (10.5ms) | Samples: 1

**Called by:**
- `shapeLiveTurn` (9)

**Calls:**
- `some` (8)

### `isRetryContinuation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/retryState.ts:189` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4242` | Self: 0.0% (1.0ms) | Total: 0.0% (8.6ms) | Samples: 1

**Called by:**
- `advance` (8)

**Calls:**
- `MessagePlacement` (6)
- `MessagePlacement` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `find` (1)

### `/(?:^\|[_./:\s])(?:html_)?render(?:\s*\([^)]*\))?$/i`
`[native code]` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `readCall` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2898` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `notedLiveShape` (1)

### `tailMidTurnShown`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:8710` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4422` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `advance` (1)

### `inputIsFresh`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/tokenSplit.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `resultTokenSplit` (1)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:513` | Self: 0.0% (1.0ms) | Total: 0.0% (11.9ms) | Samples: 1

**Called by:**
- `turnViewFrom` (11)

**Calls:**
- `isVisiblyEmptyMessage` (6)
- `isVisiblyEmptyMessage` (4)

### `continuationStart`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `turnClock` (1)

### `chatThread`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12019` | Self: 0.0% (1.0ms) | Total: 0.0% (3.3ms) | Samples: 1

**Called by:**
- `emit` (3)

**Calls:**
- `nativeBefore` (2)

### `compaction`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:611` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `longRun` (1)

### `pauseAssistantSegment`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11572` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `isAgentPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2156` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10970` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11017` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `toolEnd`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `tool` (1)

### `reduceRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:471` | Self: 0.0% (1.0ms) | Total: 0.8% (163.5ms) | Samples: 1

**Called by:**
- `reduce` (149)

**Calls:**
- `runIn` (104)
- `agentRun` (31)
- `runIn` (13)

### `ownerRecord`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `fromAgent` (1)

### `startedTasks`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:21` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11119` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10599` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `openMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:329` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:444` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `incomingPrompt` (1)

### `clearPlanScope`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/planScopeDriftStore.ts:76` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `hidesContinuedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4433` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `advance` (1)

### `ownerRecord`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:318` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `promptOf` (1)

### `pauseAssistantSegment`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11571` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `withoutAssignments`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:139` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `runIn` (1)

### `nextSeq`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:945` | Self: 0.0% (1.0ms) | Total: 0.6% (129.3ms) | Samples: 1

**Called by:**
- `sorted` (116)

**Calls:**
- `withTail` (91)
- `withTail` (12)
- `withTail` (11)
- `withTail` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1556` | Self: 0.0% (1.0ms) | Total: 0.0% (3.1ms) | Samples: 1

**Called by:**
- `turnViewFrom` (3)

**Calls:**
- `some` (2)

### `liveWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3849` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapeLiveTurn` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10492` | Self: 0.0% (1.0ms) | Total: 0.0% (3.2ms) | Samples: 1

**Called by:**
- `reduce` (3)

**Calls:**
- `copyDataProperties` (2)

### `markBackgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11161` | Self: 0.0% (1.0ms) | Total: 0.0% (3.3ms) | Samples: 1

**Called by:**
- `reduceEvent` (3)

**Calls:**
- `copyDataProperties` (2)

### `text`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/bgDoneNotice.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `bgDoneNotice` (1)

### `isBeforeFooter`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2740` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `keepsReplyRoom` (1)

### `withRecipient`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2439` | Self: 0.0% (1.0ms) | Total: 0.1% (26.6ms) | Samples: 1

**Called by:**
- `shapedTurn` (18)
- `notedLiveShape` (5)

**Calls:**
- `turnWork` (9)
- `turnWork` (7)
- `turnWork` (3)
- `turnWork` (3)

### `noticeRowText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:395` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `/\s+/`
`[native code]` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `isPullRequestCommand` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:199` | Self: 0.0% (1.0ms) | Total: 0.0% (3.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (3)

**Calls:**
- `copyDataProperties` (2)

### `withTail`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:66` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `nextSeq` (1)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `promptCountAwaited`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:16714` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `isStepRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `rowGridMark` (1)

### `rowGridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2021` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `gridMark` (1)

### `shapeAs`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `markOneRowChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `sorted` (1)

### `transcriptGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:332` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `createSimulation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:254` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `(module)` (1)

### `unwrap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:157` | Self: 0.0% (1.0ms) | Total: 0.0% (2.0ms) | Samples: 1

**Called by:**
- `runIn` (2)

**Calls:**
- `slice` (1)

### `landSteer`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `laneNotice`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneReport.ts:318` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `noticeOf` (1)

### `isEditCard`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `rowGridMark` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:287` | Self: 0.0% (1.0ms) | Total: 0.0% (4.5ms) | Samples: 1

**Called by:**
- `forEach` (4)

**Calls:**
- `update` (3)

### `placeSince`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:177` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `ChatSource`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rows/chatSource.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `seekReplay`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2242` | Self: 0.0% (1.0ms) | Total: 19.3% (3.83s) | Samples: 1

**Called by:**
- `advance` (3473)

**Calls:**
- `reduce` (3439)
- `reduce` (17)
- `reduce` (16)

### `startOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:33` | Self: 0.0% (1.0ms) | Total: 0.2% (43.3ms) | Samples: 1

**Called by:**
- `startedTasks` (39)

**Calls:**
- `subsessionCall` (38)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2712` | Self: 0.0% (1.0ms) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `shapedTurn` (2)

**Calls:**
- `copyDataProperties` (1)

### `usageStatsOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/usageStats.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `sameUsageStats` (1)

### `visit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:300` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `forEach` (1)

### `foldSegments`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1966` | Self: 0.0% (1.0ms) | Total: 0.2% (42.3ms) | Samples: 1

**Called by:**
- `shapeTurn` (38)

**Calls:**
- `answerAt` (31)
- `answerAt` (3)
- `answerAt` (3)

### `isPlumbingCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/hiddenTools.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:449` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `incomingPrompt` (1)

### `opensBackgroundTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `gridMark` (1)

### `markBackgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11151` | Self: 0.0% (1.0ms) | Total: 10.8% (2.14s) | Samples: 1

**Called by:**
- `reduceEvent` (1940)

**Calls:**
- `backgroundCall` (1742)
- `backgroundCall` (187)
- `backgroundCall` (10)

### `isStatusKind`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2759` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `isStatusRow` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10510` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `imagesFromContent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:298` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `mergeToolItem` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2694` | Self: 0.0% (1.0ms) | Total: 0.1% (24.3ms) | Samples: 1

**Called by:**
- `notedLiveShape` (14)
- `shapedTurn` (8)

**Calls:**
- `flatMap` (19)
- `flatIntoArrayWithCallback` (2)

### `footerAfter`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2435` | Self: 0.0% (1.0ms) | Total: 0.3% (75.7ms) | Samples: 1

**Called by:**
- `shapedTurn` (43)
- `notedLiveShape` (25)

**Calls:**
- `foldSegments` (38)
- `foldSegments` (11)
- `foldSegments` (7)
- `foldSegments` (6)
- `map` (4)
- `foldSegments` (1)

### `/"(?:[^"\\]\|\\.)*"\|'[^']*'/g`
`[native code]` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `callText` (1)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:570` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `incomingPrompt` (1)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:253` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `stopSeesTurnOpen`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9371` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10347` | Self: 0.0% (1.0ms) | Total: 0.0% (7.4ms) | Samples: 1

**Called by:**
- `reduce` (7)

**Calls:**
- `carryOpenCalls` (3)
- `carryOpenCalls` (3)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:169` | Self: 0.0% (1.0ms) | Total: 0.2% (51.9ms) | Samples: 1

**Called by:**
- `(anonymous)` (40)
- `shapedTurn` (7)

**Calls:**
- `experimentArm` (25)
- `experimentArm` (9)
- `experimentArm` (6)
- `experimentArm` (5)
- `experimentArm` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapeLiveTurn` (1)

### `permissionModes`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/permissionModes.ts:21` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `publishedSummary` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1973` | Self: 0.0% (1.0ms) | Total: 0.0% (2.0ms) | Samples: 1

**Called by:**
- `map` (2)

**Calls:**
- `copyDataProperties` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10976` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3948` | Self: 0.0% (1.0ms) | Total: 0.1% (24.5ms) | Samples: 1

**Called by:**
- `shapeLiveTurn` (22)

**Calls:**
- `livesUnderHeader` (14)
- `livesUnderHeader` (3)
- `livesUnderHeader` (2)
- `livesUnderHeader` (2)

### `incomingPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:366` | Self: 0.0% (1.0ms) | Total: 0.1% (25.5ms) | Samples: 1

**Called by:**
- `reduceEvent` (23)

**Calls:**
- `promptOf` (4)
- `promptOf` (4)
- `promptOf` (2)
- `promptOf` (2)
- `promptOf` (2)
- `promptOf` (1)
- `promptOf` (1)
- `promptOf` (1)
- `promptOf` (1)
- `promptOf` (1)
- `promptOf` (1)
- `promptOf` (1)
- `promptOf` (1)

### `carryOpenCalls`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9577` | Self: 0.0% (1.0ms) | Total: 0.0% (3.3ms) | Samples: 1

**Called by:**
- `reduceEvent` (3)

**Calls:**
- `find` (2)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11755` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:562` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4256` | Self: 0.0% (1.0ms) | Total: 0.0% (4.2ms) | Samples: 1

**Called by:**
- `advance` (4)

**Calls:**
- `prevDrawnRow` (3)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3369` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `flatIntoArrayWithCallback` (1)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:187` | Self: 0.0% (1.0ms) | Total: 0.0% (19.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (17)

**Calls:**
- `stringify` (16)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10995` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4418` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `advance` (1)

### `idleCompactingLine`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4433` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `rowGapLook`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:288` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `workedHeadGap` (1)

### `startedTasks`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:22` | Self: 0.0% (1.0ms) | Total: 0.2% (44.3ms) | Samples: 1

**Called by:**
- `shapeTurn` (40)

**Calls:**
- `startOf` (39)

### `isReceivedLine`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:44` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `readMember` (1)

### `footerEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `rowEdge` (1)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `(module)` (1)

### `continuationStart`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4242` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `turnClock` (1)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:345` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `(module)` (1)

### `dropOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:589` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `delete` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12011` | Self: 0.0% (1.0ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `emit` (2)

**Calls:**
- `copyDataProperties` (1)

### `steeredAsk`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2039` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `prefixFlatMap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:144` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `read` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3914` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapeLiveTurn` (1)

### `endAssistantSegment`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:282` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11930` | Self: 0.0% (1.0ms) | Total: 0.0% (1.9ms) | Samples: 1

**Called by:**
- `emit` (2)

**Calls:**
- `sessionEntryList` (1)

### `earlierRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4828` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `liveFoldHidesWork` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2699` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `notedLiveShape` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10942` | Self: 0.0% (1.0ms) | Total: 0.0% (6.4ms) | Samples: 1

**Called by:**
- `reduce` (6)

**Calls:**
- `endAssistantSegment` (4)
- `endAssistantSegment` (1)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:919` | Self: 0.0% (1.0ms) | Total: 0.3% (78.4ms) | Samples: 1

**Called by:**
- `emitNow` (69)

**Calls:**
- `noteKeptPrefix` (24)
- `noteKeptPrefix` (13)
- `noteKeptPrefix` (12)
- `noteKeptPrefix` (8)
- `noteKeptPrefix` (6)
- `noteKeptPrefix` (4)
- `noteKeptPrefix` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11882` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `emit` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:963` | Self: 0.0% (1.0ms) | Total: 0.0% (5.5ms) | Samples: 1

**Called by:**
- `advance` (5)

**Calls:**
- `copyDataProperties` (4)

### `afterSends`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4495` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `MessagePlacement`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:18` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11940` | Self: 0.0% (1.0ms) | Total: 0.0% (4.5ms) | Samples: 1

**Called by:**
- `emit` (4)

**Calls:**
- `copyDataProperties` (3)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2291` | Self: 0.0% (999us) | Total: 0.0% (999us) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `observeWorking`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11628` | Self: 0.0% (998us) | Total: 0.0% (998us) | Samples: 1

**Called by:**
- `emitNow` (1)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:305` | Self: 0.0% (998us) | Total: 0.0% (3.3ms) | Samples: 1

**Called by:**
- `(module)` (3)

**Calls:**
- `isTurnPrompt` (2)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1547` | Self: 0.0% (997us) | Total: 0.0% (997us) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4843` | Self: 0.0% (995us) | Total: 0.0% (995us) | Samples: 1

**Called by:**
- `flatIntoArrayWithCallback` (1)

### `chatThread`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:8791` | Self: 0.0% (994us) | Total: 0.0% (994us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts` | Self: 0.0% (994us) | Total: 0.0% (994us) | Samples: 1

**Called by:**
- `prefixFlatMap` (1)

### `withTailAnswers`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3224` | Self: 0.0% (993us) | Total: 0.0% (993us) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `markRecovered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (990us) | Total: 0.0% (990us) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `rowFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:419` | Self: 0.0% (989us) | Total: 0.0% (989us) | Samples: 1

**Called by:**
- `pullRequestRowKey` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10640` | Self: 0.0% (987us) | Total: 0.0% (987us) | Samples: 1

**Called by:**
- `reduce` (1)

### `sameUsageStats`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/usageStats.ts:86` | Self: 0.0% (986us) | Total: 0.0% (3.2ms) | Samples: 1

**Called by:**
- `publishedSummary` (3)

**Calls:**
- `usageStatsOf` (1)
- `usageStatsOf` (1)

### `serialOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts` | Self: 0.0% (985us) | Total: 0.0% (985us) | Samples: 1

**Called by:**
- `markOneRowChange` (1)

### `sessionEntryList`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11633` | Self: 0.0% (982us) | Total: 0.0% (982us) | Samples: 1

**Called by:**
- `emitNow` (1)

### `Float64Array`
`[native code]` | Self: 0.0% (979us) | Total: 0.0% (979us) | Samples: 1

**Called by:**
- `freshLayoutArrays` (1)

### `foldedBackgroundIds`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` | Self: 0.0% (978us) | Total: 0.0% (978us) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4910` | Self: 0.0% (977us) | Total: 0.0% (977us) | Samples: 1

**Called by:**
- `filter` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5015` | Self: 0.0% (976us) | Total: 0.0% (976us) | Samples: 1

**Called by:**
- `every` (1)

### `settingsAskCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/githubConnect.ts` | Self: 0.0% (975us) | Total: 0.0% (975us) | Samples: 1

**Called by:**
- `githubConnectNeed` (1)

### `afterSends`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (972us) | Total: 0.0% (972us) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `autoResumeAttempt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/autoResumeStatus.ts:11` | Self: 0.0% (972us) | Total: 0.0% (972us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4552` | Self: 0.0% (971us) | Total: 0.0% (971us) | Samples: 1

**Called by:**
- `codexLiveTurn` (1)

### `isVisiblyEmptyMessage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:62` | Self: 0.0% (970us) | Total: 0.0% (970us) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `liveWait`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4629` | Self: 0.0% (970us) | Total: 0.0% (970us) | Samples: 1

**Called by:**
- `codexLiveTurn` (1)

### `workedHeadGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:265` | Self: 0.0% (970us) | Total: 0.0% (7.2ms) | Samples: 1

**Called by:**
- `transcriptGap` (6)
- `layoutConversation` (1)

**Calls:**
- `workedHeadGapLook` (6)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10836` | Self: 0.0% (970us) | Total: 0.0% (970us) | Samples: 1

**Called by:**
- `reduce` (1)

### `reduceRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:426` | Self: 0.0% (969us) | Total: 0.0% (969us) | Samples: 1

**Called by:**
- `reduce` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2309` | Self: 0.0% (968us) | Total: 0.0% (15.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (13)

**Calls:**
- `find` (12)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:322` | Self: 0.0% (968us) | Total: 0.0% (12.4ms) | Samples: 1

**Called by:**
- `forEach` (9)

**Calls:**
- `text` (4)
- `update` (4)

### `transcriptGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:320` | Self: 0.0% (968us) | Total: 0.0% (968us) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `(module)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2068` | Self: 0.0% (967us) | Total: 0.0% (967us) | Samples: 1

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2549` | Self: 0.0% (966us) | Total: 0.0% (6.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (4)
- `notedLiveShape` (2)

**Calls:**
- `some` (5)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10746` | Self: 0.0% (966us) | Total: 0.0% (966us) | Samples: 1

**Called by:**
- `reduce` (1)

### `lastWalkthrough`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/walkthroughModel.ts` | Self: 0.0% (965us) | Total: 0.0% (965us) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4191` | Self: 0.0% (963us) | Total: 0.1% (24.7ms) | Samples: 1

**Called by:**
- `advance` (23)

**Calls:**
- `gridScale` (21)
- `gridScale` (1)

### `turnStopCause`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (963us) | Total: 0.0% (963us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `staysOut`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3403` | Self: 0.0% (962us) | Total: 0.0% (962us) | Samples: 1

**Called by:**
- `out` (1)

### `compound`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:78` | Self: 0.0% (962us) | Total: 0.0% (962us) | Samples: 1

**Called by:**
- `list` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10380` | Self: 0.0% (961us) | Total: 0.2% (45.9ms) | Samples: 1

**Called by:**
- `reduce` (42)

**Calls:**
- `incomingPrompt` (23)
- `withSender` (6)
- `incomingPrompt` (6)
- `incomingPrompt` (2)
- `incomingPrompt` (2)
- `withSender` (1)
- `withSender` (1)

### `mcpCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:54` | Self: 0.0% (961us) | Total: 0.1% (32.9ms) | Samples: 1

**Called by:**
- `subsessionCall` (30)

**Calls:**
- `readMcpCall` (27)
- `readMcpCall` (2)

### `readWord`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts` | Self: 0.0% (960us) | Total: 0.0% (960us) | Samples: 1

**Called by:**
- `lex` (1)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:559` | Self: 0.0% (959us) | Total: 0.0% (959us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2402` | Self: 0.0% (957us) | Total: 0.1% (22.5ms) | Samples: 1

**Called by:**
- `shapedTurn` (11)
- `notedLiveShape` (9)

**Calls:**
- `filter` (11)
- `withoutWrapUp` (8)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9906` | Self: 0.0% (957us) | Total: 0.0% (957us) | Samples: 1

**Called by:**
- `reduce` (1)

### `shapeLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3787` | Self: 0.0% (957us) | Total: 0.2% (57.6ms) | Samples: 1

**Called by:**
- `liveTurn` (52)

**Calls:**
- `filter` (51)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10694` | Self: 0.0% (955us) | Total: 0.0% (955us) | Samples: 1

**Called by:**
- `reduce` (1)

### `out`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (955us) | Total: 0.0% (955us) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `showsTimestamp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts` | Self: 0.0% (955us) | Total: 0.0% (955us) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `list`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:18` | Self: 0.0% (954us) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `shellCommands` (2)

**Calls:**
- `includes` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:800` | Self: 0.0% (953us) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `advance` (2)

**Calls:**
- `some` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/perf.ts:330` | Self: 0.0% (953us) | Total: 0.0% (953us) | Samples: 1

**Called by:**
- `AcpmuxPerf` (1)

### `headsOwnTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (952us) | Total: 0.0% (952us) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11726` | Self: 0.0% (952us) | Total: 0.0% (952us) | Samples: 1

**Called by:**
- `emitNow` (1)

### `view`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rows/chatSource.ts` | Self: 0.0% (952us) | Total: 0.0% (952us) | Samples: 1

**Called by:**
- `emitNow` (1)

### `renderCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/renderCall.ts:46` | Self: 0.0% (949us) | Total: 0.0% (949us) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:914` | Self: 0.0% (948us) | Total: 1.6% (321.6ms) | Samples: 1

**Called by:**
- `emitNow` (290)

**Calls:**
- `nextSeq` (173)
- `nextSeq` (116)

### `isLineRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (948us) | Total: 0.0% (948us) | Samples: 1

**Called by:**
- `isReceivedLine` (1)

### `liveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (947us) | Total: 0.0% (947us) | Samples: 1

**Called by:**
- `notedLiveShape` (1)

### `isIncomingRunLine`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2867` | Self: 0.0% (942us) | Total: 0.0% (3.1ms) | Samples: 1

**Called by:**
- `isLineRow` (2)
- `isReceivedLine` (1)

**Calls:**
- `isIncomingLine` (2)

### `relayEnvelope`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/relayEnvelope.ts:37` | Self: 0.0% (942us) | Total: 0.0% (942us) | Samples: 1

**Called by:**
- `incomingPrompt` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1463` | Self: 0.0% (939us) | Total: 0.0% (939us) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:342` | Self: 0.0% (939us) | Total: 0.0% (939us) | Samples: 1

**Called by:**
- `set` (1)

### `isCompletedPlumbingTool`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/hiddenTools.ts` | Self: 0.0% (938us) | Total: 0.0% (938us) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `appendLaneNotice`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts` | Self: 0.0% (936us) | Total: 0.0% (936us) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `transcriptGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:348` | Self: 0.0% (934us) | Total: 0.0% (5.7ms) | Samples: 1

**Called by:**
- `layoutConversation` (5)

**Calls:**
- `footerWorkingGapLook` (4)

### `startedTasks`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:20` | Self: 0.0% (933us) | Total: 0.0% (933us) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `get`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts:28` | Self: 0.0% (933us) | Total: 0.0% (933us) | Samples: 1

**Called by:**
- `member` (1)

### `readMember`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:98` | Self: 0.0% (932us) | Total: 0.0% (932us) | Samples: 1

**Called by:**
- `member` (1)

### ````/\?\|```\|~~~\|\n\s*\n\|^\s*(?:[-*+]\|\d+[.)])\s\|\]\(\|https?:\/\//m````
`[native code]` | Self: 0.0% (932us) | Total: 0.0% (932us) | Samples: 1

**Called by:**
- `isTakeaway` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10742` | Self: 0.0% (931us) | Total: 0.0% (931us) | Samples: 1

**Called by:**
- `reduce` (1)

### `foldedRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:193` | Self: 0.0% (931us) | Total: 0.0% (931us) | Samples: 1

**Called by:**
- `foldMessageRuns` (1)

### `sinceAboveWorked`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1659` | Self: 0.0% (927us) | Total: 0.0% (4.4ms) | Samples: 1

**Called by:**
- `shapedTurn` (4)

**Calls:**
- `findIndex` (3)

### `incomingPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:352` | Self: 0.0% (927us) | Total: 0.0% (6.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (6)

**Calls:**
- `fromAgent` (2)
- `relayEnvelope` (1)
- `fromAgent` (1)
- `relayEnvelope` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:21` | Self: 0.0% (926us) | Total: 0.0% (3.1ms) | Samples: 1

**Called by:**
- `filter` (3)

**Calls:**
- `isCompletedPlumbingTool` (1)
- `isCompletedPlumbingTool` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10889` | Self: 0.0% (926us) | Total: 0.0% (5.1ms) | Samples: 1

**Called by:**
- `reduce` (5)

**Calls:**
- `copyDataProperties` (4)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:719` | Self: 0.0% (925us) | Total: 0.0% (925us) | Samples: 1

**Called by:**
- `advance` (1)

### `callText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:128` | Self: 0.0% (924us) | Total: 0.0% (2.0ms) | Samples: 1

**Called by:**
- `pullRequestSourceCommand` (2)

**Calls:**
- `/(?<!<)<<-?[ \t]*(['"]?)([A-Za-z_]\w*)\1([^\n]*)\n[\s\S]*?\n[ \t]*\2(?=[ \t]*(?:\n\|$))/g` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2717` | Self: 0.0% (924us) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `shapedTurn` (2)

**Calls:**
- `copyDataProperties` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2481` | Self: 0.0% (922us) | Total: 0.0% (19.3ms) | Samples: 1

**Called by:**
- `notedLiveShape` (10)
- `shapedTurn` (8)

**Calls:**
- `repliesIn` (8)
- `repliesIn` (6)
- `repliesIn` (3)

### `isStatusKind`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2762` | Self: 0.0% (922us) | Total: 0.0% (922us) | Samples: 1

**Called by:**
- `rowGridMark` (1)

### `turnClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4203` | Self: 0.0% (920us) | Total: 0.0% (11.0ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (10)

**Calls:**
- `findIndex` (9)

### `sentByChief`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:667` | Self: 0.0% (919us) | Total: 0.0% (919us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `namedIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` | Self: 0.0% (918us) | Total: 0.0% (918us) | Samples: 1

**Called by:**
- `reduce` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1977` | Self: 0.0% (918us) | Total: 0.0% (3.1ms) | Samples: 1

**Called by:**
- `map` (3)

**Calls:**
- `copyDataProperties` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:243` | Self: 0.0% (917us) | Total: 0.0% (917us) | Samples: 1

**Called by:**
- `map` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11918` | Self: 0.0% (917us) | Total: 0.0% (917us) | Samples: 1

**Called by:**
- `emit` (1)

### `steeredAsk`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (917us) | Total: 0.0% (917us) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `turnClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4194` | Self: 0.0% (917us) | Total: 0.1% (24.0ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (16)
- `shapeTurn` (6)

**Calls:**
- `continuationStart` (16)
- `continuationStart` (2)
- `continuationStart` (1)
- `continuationStart` (1)
- `continuationStart` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3968` | Self: 0.0% (916us) | Total: 0.0% (6.5ms) | Samples: 1

**Called by:**
- `shapeLiveTurn` (6)

**Calls:**
- `copyDataProperties` (5)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts:180` | Self: 0.0% (916us) | Total: 0.0% (916us) | Samples: 1

**Called by:**
- `some` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10945` | Self: 0.0% (916us) | Total: 0.0% (916us) | Samples: 1

**Called by:**
- `reduce` (1)

### `callText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:126` | Self: 0.0% (915us) | Total: 0.0% (915us) | Samples: 1

**Called by:**
- `pullRequestSourceCommand` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11942` | Self: 0.0% (912us) | Total: 0.1% (29.7ms) | Samples: 1

**Called by:**
- `emit` (27)

**Calls:**
- `publishedSummary` (3)
- `publishedSummary` (3)
- `publishedSummary` (3)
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
- `publishedSummary` (1)
- `publishedSummary` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3935` | Self: 0.0% (910us) | Total: 0.1% (37.4ms) | Samples: 1

**Called by:**
- `shapeLiveTurn` (35)

**Calls:**
- `turnClock` (16)
- `turnClock` (10)
- `turnClock` (4)
- `turnClock` (3)
- `turnClock` (1)

### `getTime`
`[native code]` | Self: 0.0% (909us) | Total: 0.0% (909us) | Samples: 1

**Called by:**
- `hasTimestamp` (1)

### `harnessIntoStretches`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (907us) | Total: 0.0% (907us) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4324` | Self: 0.0% (907us) | Total: 0.0% (907us) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `harnessIntoStretches`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2186` | Self: 0.0% (906us) | Total: 0.0% (906us) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11893` | Self: 0.0% (905us) | Total: 0.0% (1.8ms) | Samples: 1

**Called by:**
- `emit` (2)

**Calls:**
- `view` (1)

### `isQuietThought`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts` | Self: 0.0% (899us) | Total: 0.0% (899us) | Samples: 1

**Called by:**
- `every` (1)

### `compound`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:48` | Self: 0.0% (898us) | Total: 0.0% (898us) | Samples: 1

**Called by:**
- `list` (1)

### `/\.{3,}\|\u2026/g`
`[native code]` | Self: 0.0% (895us) | Total: 0.0% (895us) | Samples: 1

**Called by:**
- `isWorkNarration` (1)

### `transcriptGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:349` | Self: 0.0% (893us) | Total: 0.0% (893us) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `joins`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:265` | Self: 0.0% (893us) | Total: 0.2% (53.3ms) | Samples: 1

**Called by:**
- `foldMessageRuns` (49)

**Calls:**
- `member` (40)
- `member` (8)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3361` | Self: 0.0% (888us) | Total: 0.0% (15.1ms) | Samples: 1

**Called by:**
- `flatIntoArrayWithCallback` (14)

**Calls:**
- `flatMap` (13)

### `answeredInChat`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9709` | Self: 0.0% (880us) | Total: 0.0% (880us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10600` | Self: 0.0% (0us) | Total: 0.5% (113.6ms) | Samples: 0

**Called by:**
- `reduce` (102)

**Calls:**
- `set` (42)
- `set` (28)
- `set` (13)
- `set` (10)
- `set` (4)
- `set` (3)
- `set` (2)

### `markBackgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11163` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `copyDataProperties` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10487` | Self: 0.0% (0us) | Total: 0.0% (904us) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `copyDataProperties` (1)

### `withoutDrafts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3583` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `flatIntoArrayWithCallback` (2)

**Calls:**
- `filter` (2)

### `incomingPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:363` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `reduceEvent` (2)

**Calls:**
- `senderProven` (2)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11738` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `emitNow` (1)

**Calls:**
- `copyDataProperties` (1)

### `onlyQuietThoughts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:3459` | Self: 0.0% (0us) | Total: 0.0% (3.1ms) | Samples: 0

**Called by:**
- `drawsNoWork` (2)
- `(anonymous)` (1)

**Calls:**
- `mergeThoughts` (2)
- `every` (1)

### `bound require`
`[native code]` | Self: 0.0% (0us) | Total: 0.5% (111.2ms) | Samples: 0

**Called by:**
- `(anonymous)` (1)

**Calls:**
- `require` (1)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:563` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `incomingPrompt` (2)

**Calls:**
- `shownNoticeBody` (1)
- `noticeBody` (1)

### `prompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:136` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `longRun` (1)

**Calls:**
- `record` (1)

### `tool`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:494` | Self: 0.0% (0us) | Total: 0.0% (10.8ms) | Samples: 0

**Called by:**
- `longRun` (10)

**Calls:**
- `toolEnd` (7)
- `record` (1)
- `toolEnd` (1)
- `record` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10477` | Self: 0.0% (0us) | Total: 0.0% (4.6ms) | Samples: 0

**Called by:**
- `reduce` (4)

**Calls:**
- `copyDataProperties` (4)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:853` | Self: 0.0% (0us) | Total: 0.1% (30.3ms) | Samples: 0

**Called by:**
- `(module)` (25)

**Calls:**
- `say` (15)
- `say` (10)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11908` | Self: 0.0% (0us) | Total: 0.0% (3.3ms) | Samples: 0

**Called by:**
- `emit` (3)

**Calls:**
- `noteReplace` (3)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:178` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `memberOf` (1)

### `transcriptGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:380` | Self: 0.0% (0us) | Total: 0.0% (5.2ms) | Samples: 0

**Called by:**
- `layoutConversation` (5)

**Calls:**
- `liveStepGap` (5)

### `pauseAssistantSegment`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11570` | Self: 0.0% (0us) | Total: 0.0% (11.4ms) | Samples: 0

**Called by:**
- `reduceEvent` (10)

**Calls:**
- `endAssistantSegment` (10)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2693` | Self: 0.0% (0us) | Total: 0.0% (6.9ms) | Samples: 0

**Called by:**
- `shapedTurn` (4)
- `notedLiveShape` (2)

**Calls:**
- `flatMap` (5)
- `flatIntoArrayWithCallback` (1)

### `sameShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1635` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `sameShape` (1)

**Calls:**
- `sameShape` (1)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:616` | Self: 0.0% (0us) | Total: 0.0% (4.7ms) | Samples: 0

**Called by:**
- `incomingPrompt` (4)

**Calls:**
- `agentSigned` (2)
- `agentSigned` (1)
- `agentSigned` (1)

### `agentRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:108` | Self: 0.0% (0us) | Total: 0.1% (34.8ms) | Samples: 0

**Called by:**
- `reduceRun` (31)

**Calls:**
- `runIn` (27)
- `runIn` (4)

### `replay`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2215` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `createSimulation` (2)

**Calls:**
- `sort` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2723` | Self: 0.0% (0us) | Total: 0.0% (2.4ms) | Samples: 0

**Called by:**
- `notedLiveShape` (2)

**Calls:**
- `copyDataProperties` (2)

### `senderRecord`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/senderIdentity.ts:64` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `withSender` (1)

**Calls:**
- `word` (1)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:928` | Self: 0.0% (0us) | Total: 0.0% (7.1ms) | Samples: 0

**Called by:**
- `emitNow` (7)

**Calls:**
- `publish` (7)

### `promptEndsBackground`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:1913` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `openBackgroundsBefore` (1)

### `continuationStart`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4248` | Self: 0.0% (0us) | Total: 0.0% (2.5ms) | Samples: 0

**Called by:**
- `turnClock` (2)

**Calls:**
- `some` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2929` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `notedLiveShape` (1)

**Calls:**
- `copyDataProperties` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3362` | Self: 0.0% (0us) | Total: 0.0% (8.6ms) | Samples: 0

**Called by:**
- `flatIntoArrayWithCallback` (8)

**Calls:**
- `renderCall` (8)

### `(module)`
`/tmp/ptb6prof/bench-advance.ts:6` | Self: 0.0% (0us) | Total: 0.1% (26.3ms) | Samples: 0

**Calls:**
- `createSimulation` (8)
- `createSimulation` (8)
- `createSimulation` (4)
- `createSimulation` (1)
- `createSimulation` (1)
- `createSimulation` (1)
- `createSimulation` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11891` | Self: 0.0% (0us) | Total: 0.0% (2.3ms) | Samples: 0

**Called by:**
- `emit` (2)

**Calls:**
- `placeSince` (1)
- `placeSince` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2468` | Self: 0.0% (0us) | Total: 0.0% (1.9ms) | Samples: 0

**Called by:**
- `shapedTurn` (2)

**Calls:**
- `steeredAsk` (1)
- `steeredAsk` (1)

### `mergeThoughts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts:39` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `onlyQuietThoughts` (2)

**Calls:**
- `some` (2)

### `claudeInPlace`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:67` | Self: 0.0% (0us) | Total: 0.0% (2.9ms) | Samples: 0

**Called by:**
- `turnFoldStyle` (3)

**Calls:**
- `experimentArm` (3)

### `answerAt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1807` | Self: 0.0% (0us) | Total: 0.1% (34.7ms) | Samples: 0

**Called by:**
- `foldSegments` (31)

**Calls:**
- `isTakeaway` (21)
- `isTakeaway` (4)
- `isTakeaway` (3)
- `isTakeaway` (2)
- `isReply` (1)

### `think`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:283` | Self: 0.0% (0us) | Total: 0.0% (17.4ms) | Samples: 0

**Called by:**
- `longRun` (14)

**Calls:**
- `forEach` (9)
- `chunked` (4)
- `chunked` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10583` | Self: 0.0% (0us) | Total: 0.0% (2.5ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `promptRoot` (2)

### `readMcpCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:69` | Self: 0.0% (0us) | Total: 0.1% (29.8ms) | Samples: 0

**Called by:**
- `mcpCall` (27)

**Calls:**
- `parseJSON` (27)

### `labelledFirst`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:891` | Self: 0.0% (0us) | Total: 0.0% (1.3ms) | Samples: 0

**Called by:**
- `agentSigned` (1)

**Calls:**
- `exec` (1)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:550` | Self: 0.0% (0us) | Total: 0.0% (4.5ms) | Samples: 0

**Called by:**
- `reduceEvent` (4)

**Calls:**
- `Symbol` (4)

### `shownQueue`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:13920` | Self: 0.0% (0us) | Total: 0.0% (11.1ms) | Samples: 0

**Called by:**
- `emitNow` (10)

**Calls:**
- `offersShown` (10)

### `rowGridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2020` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `gridMark` (1)

**Calls:**
- `isStepRow` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2710` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `notedLiveShape` (1)
- `shapedTurn` (1)

**Calls:**
- `copyDataProperties` (2)

### `member`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:66` | Self: 0.0% (0us) | Total: 0.2% (43.9ms) | Samples: 0

**Called by:**
- `joins` (40)

**Calls:**
- `set` (31)
- `readMember` (5)
- `readMember` (2)
- `readMember` (1)
- `readMember` (1)

### `rowGridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2018` | Self: 0.0% (0us) | Total: 0.0% (3.3ms) | Samples: 0

**Called by:**
- `gridMark` (3)

**Calls:**
- `isEditCard` (2)
- `isEditCard` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9962` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `chatThread` (1)
- `chatThread` (1)

### `isLiveStep`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1888` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `rowGridMark` (2)

**Calls:**
- `isLiveLine` (1)
- `isStatusRow` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10348` | Self: 0.0% (0us) | Total: 0.0% (6.3ms) | Samples: 0

**Called by:**
- `reduce` (6)

**Calls:**
- `clear` (6)

### `shapeLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3789` | Self: 0.0% (0us) | Total: 0.0% (4.5ms) | Samples: 0

**Called by:**
- `liveTurn` (4)

**Calls:**
- `some` (4)

### `think`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4560` | Self: 0.0% (0us) | Total: 0.0% (10.5ms) | Samples: 0

**Called by:**
- `liveClock` (7)
- `liveClock` (2)

**Calls:**
- `dated` (9)

### `replay`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2214` | Self: 0.0% (0us) | Total: 0.0% (4.5ms) | Samples: 0

**Called by:**
- `createSimulation` (4)

**Calls:**
- `filter` (4)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:284` | Self: 0.0% (0us) | Total: 0.0% (2.9ms) | Samples: 0

**Called by:**
- `forEach` (3)

**Calls:**
- `record` (2)
- `record` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10354` | Self: 0.0% (0us) | Total: 0.0% (2.4ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `offerResult` (1)
- `offerResult` (1)

### `AcpmuxPerf`
`[native code]` | Self: 0.0% (0us) | Total: 0.0% (953us) | Samples: 0

**Called by:**
- `(module)` (1)

**Calls:**
- `(anonymous)` (1)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:285` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `(anonymous)` (2)

**Calls:**
- `foldedRun` (1)
- `foldedRun` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1540` | Self: 0.0% (0us) | Total: 0.0% (6.8ms) | Samples: 0

**Called by:**
- `turnViewFrom` (6)

**Calls:**
- `isVisiblyEmptyMessage` (4)
- `isVisiblyEmptyMessage` (1)
- `isVisiblyEmptyMessage` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10411` | Self: 0.0% (0us) | Total: 0.0% (880us) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `answeredInChat` (1)

### `keepsRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4885` | Self: 0.0% (0us) | Total: 0.1% (39.2ms) | Samples: 0

**Called by:**
- `shape` (22)
- `liveFoldHidesWork` (13)

**Calls:**
- `some` (35)

### `repliesIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2066` | Self: 0.0% (0us) | Total: 0.0% (6.3ms) | Samples: 0

**Called by:**
- `shapeTurn` (6)

**Calls:**
- `isTakeaway` (4)
- `isTakeaway` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10317` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `cloneObject` (1)

### `callDescription`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:218` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `mergeToolItem` (1)

**Calls:**
- `stringValue` (1)

### `publishedSubagentViews`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:15979` | Self: 0.0% (0us) | Total: 0.0% (11.6ms) | Samples: 0

**Called by:**
- `emitNow` (10)

**Calls:**
- `views` (4)
- `views` (3)
- `views` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10737` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `copyDataProperties` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2679` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `notedLiveShape` (1)
- `shapedTurn` (1)

**Calls:**
- `experimentArm` (1)
- `experimentArm` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:619` | Self: 0.0% (0us) | Total: 0.0% (4.5ms) | Samples: 0

**Called by:**
- `prefixFlatMap` (4)

**Calls:**
- `isSubagentGroup` (4)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4312` | Self: 0.0% (0us) | Total: 0.0% (999us) | Samples: 0

**Called by:**
- `shapeLiveRows` (1)

**Calls:**
- `compactPrompt` (1)

### `(module)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts:57` | Self: 0.0% (0us) | Total: 0.2% (42.2ms) | Samples: 0

**Calls:**
- `paneLanguage` (1)

### `saysTitle`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:389` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `shownNoticeBody` (1)

**Calls:**
- `replace` (1)

### `toolEnd`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:503` | Self: 0.0% (0us) | Total: 0.0% (7.2ms) | Samples: 0

**Called by:**
- `tool` (7)

**Calls:**
- `update` (7)

### `turnArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1379` | Self: 0.0% (0us) | Total: 0.0% (4.5ms) | Samples: 0

**Called by:**
- `turnViewFrom` (4)

**Calls:**
- `experimentArm` (3)
- `experimentArm` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10772` | Self: 0.0% (0us) | Total: 0.0% (4.7ms) | Samples: 0

**Called by:**
- `reduce` (4)

**Calls:**
- `reduceAgentPair` (1)
- `reduceLiveState` (1)
- `reduceLiveState` (1)
- `reduceLiveState` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11910` | Self: 0.0% (0us) | Total: 0.0% (13.4ms) | Samples: 0

**Called by:**
- `emit` (12)

**Calls:**
- `markAgentProgressSource` (12)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11725` | Self: 0.0% (0us) | Total: 0.0% (1.9ms) | Samples: 0

**Called by:**
- `emitNow` (2)

**Calls:**
- `taskGoal` (2)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:332` | Self: 0.0% (0us) | Total: 0.6% (133.7ms) | Samples: 0

**Called by:**
- `(module)` (116)

**Calls:**
- `withSubagentLines` (107)
- `withSubagentLines` (5)
- `withSubagentLines` (4)

### `(module)`
`/tmp/ptb6prof/bench-advance.ts:5` | Self: 0.0% (0us) | Total: 0.4% (81.7ms) | Samples: 0

**Calls:**
- `longRun` (25)
- `longRun` (18)
- `longRun` (14)
- `longRun` (3)
- `longRun` (3)
- `longRun` (3)
- `longRun` (1)
- `longRun` (1)
- `longRun` (1)

### `background`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:526` | Self: 0.0% (0us) | Total: 0.0% (1.9ms) | Samples: 0

**Called by:**
- `longRun` (2)

**Calls:**
- `update` (2)

### `backgroundTask`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:98` | Self: 0.0% (0us) | Total: 0.0% (3.5ms) | Samples: 0

**Called by:**
- `reduceEvent` (3)

**Calls:**
- `copyDataProperties` (2)
- `trim` (1)

### `say`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:320` | Self: 0.0% (0us) | Total: 0.0% (19.0ms) | Samples: 0

**Called by:**
- `longRun` (15)
- `longRun` (2)

**Calls:**
- `chunked` (15)
- `chunked` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10739` | Self: 0.0% (0us) | Total: 0.0% (7.9ms) | Samples: 0

**Called by:**
- `reduce` (7)

**Calls:**
- `turnTotals` (3)
- `turnTotals` (3)
- `turnTotals` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10393` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `noticeRowText` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4406` | Self: 0.0% (0us) | Total: 0.0% (16.7ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (15)

**Calls:**
- `liveWait` (11)
- `liveWait` (2)
- `liveWait` (1)
- `liveWait` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1566` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `turnViewFrom` (2)

**Calls:**
- `set` (2)

### `isWorkNarration`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5013` | Self: 0.0% (0us) | Total: 0.0% (8.9ms) | Samples: 0

**Called by:**
- `isTakeaway` (8)

**Calls:**
- `every` (8)

### `renderRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3359` | Self: 0.0% (0us) | Total: 0.0% (18.2ms) | Samples: 0

**Called by:**
- `(anonymous)` (17)

**Calls:**
- `flatMap` (17)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:768` | Self: 0.0% (0us) | Total: 0.0% (11.5ms) | Samples: 0

**Called by:**
- `advance` (10)

**Calls:**
- `experimentArm` (5)
- `experimentArm` (3)
- `experimentArm` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2927` | Self: 0.0% (0us) | Total: 0.0% (1.8ms) | Samples: 0

**Called by:**
- `notedLiveShape` (1)
- `shapedTurn` (1)

**Calls:**
- `copyDataProperties` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2932` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `copyDataProperties` (1)

### `backgroundEnds`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:537` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `longRun` (1)

**Calls:**
- `splice` (1)

### `agentSigned`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:958` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `promptOf` (2)

**Calls:**
- `namedFirst` (1)
- `namedFirst` (1)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11764` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `emitNow` (1)

**Calls:**
- `permissionModes` (1)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9887` | Self: 0.0% (0us) | Total: 0.0% (19.5ms) | Samples: 0

**Called by:**
- `seekReplay` (17)

**Calls:**
- `namedIn` (16)
- `namedIn` (1)

### `replay`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2210` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `createSimulation` (2)

**Calls:**
- `AcpmuxDirectClient` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10471` | Self: 0.0% (0us) | Total: 0.0% (16.2ms) | Samples: 0

**Called by:**
- `reduce` (15)

**Calls:**
- `set` (4)
- `set` (3)
- `set` (2)
- `set` (2)
- `set` (2)
- `set` (1)
- `set` (1)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:199` | Self: 0.0% (0us) | Total: 0.4% (96.6ms) | Samples: 0

**Called by:**
- `cachedToolFindings` (90)

**Calls:**
- `pullRequestSourceCommand` (90)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:857` | Self: 0.0% (0us) | Total: 0.0% (3.4ms) | Samples: 0

**Called by:**
- `(module)` (3)

**Calls:**
- `say` (2)
- `say` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9909` | Self: 0.0% (0us) | Total: 0.0% (16.0ms) | Samples: 0

**Called by:**
- `reduce` (15)

**Calls:**
- `unsentTaken` (14)
- `unsentTaken` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10577` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `stopSeesTurnOpen` (1)
- `stopSeesTurnOpen` (1)

### `answerAt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1799` | Self: 0.0% (0us) | Total: 0.0% (3.3ms) | Samples: 0

**Called by:**
- `foldSegments` (3)

**Calls:**
- `some` (3)

### `cachedToolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:358` | Self: 0.0% (0us) | Total: 0.8% (174.3ms) | Samples: 0

**Called by:**
- `activityFindings` (160)

**Calls:**
- `toolFindings` (90)
- `toolFindings` (25)
- `toolFindings` (21)
- `toolFindings` (11)
- `toolFindings` (6)
- `toolFindings` (6)
- `toolFindings` (1)

### `takeChangedProgress`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:90` | Self: 0.0% (0us) | Total: 0.0% (3.3ms) | Samples: 0

**Called by:**
- `emitNow` (3)

**Calls:**
- `fromEntries` (3)

### `createSimulation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:242` | Self: 0.0% (0us) | Total: 0.0% (9.0ms) | Samples: 0

**Called by:**
- `(module)` (8)

**Calls:**
- `replay` (4)
- `replay` (2)
- `replay` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10278` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `bgDoneNotice` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11034` | Self: 0.0% (0us) | Total: 1.1% (233.6ms) | Samples: 0

**Called by:**
- `reduce` (213)

**Calls:**
- `set` (189)
- `set` (9)
- `set` (6)
- `set` (4)
- `set` (4)
- `set` (1)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:270` | Self: 0.0% (0us) | Total: 0.2% (53.3ms) | Samples: 0

**Called by:**
- `(anonymous)` (43)
- `shapedTurn` (6)

**Calls:**
- `joins` (49)

### `steeredLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4059` | Self: 0.0% (0us) | Total: 0.0% (4.2ms) | Samples: 0

**Called by:**
- `shapeTurn` (4)

**Calls:**
- `umbrellaSteers` (4)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2613` | Self: 0.0% (0us) | Total: 0.0% (3.5ms) | Samples: 0

**Called by:**
- `shapedTurn` (3)

**Calls:**
- `experimentArm` (1)
- `experimentArm` (1)
- `experimentArm` (1)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:556` | Self: 0.0% (0us) | Total: 0.0% (949us) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `noteChange` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2571` | Self: 0.0% (0us) | Total: 0.0% (19.6ms) | Samples: 0

**Called by:**
- `filter` (18)

**Calls:**
- `out` (11)
- `out` (4)
- `some` (2)
- `out` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:165` | Self: 0.0% (0us) | Total: 0.0% (3.6ms) | Samples: 0

**Called by:**
- `reduceEvent` (3)

**Calls:**
- `inputPath` (3)

### `steerDialogueIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5066` | Self: 0.0% (0us) | Total: 0.0% (3.3ms) | Samples: 0

**Called by:**
- `shapeTurn` (3)

**Calls:**
- `isReply` (3)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1443` | Self: 0.0% (0us) | Total: 0.0% (10.8ms) | Samples: 0

**Called by:**
- `turnViewFrom` (10)

**Calls:**
- `filter` (10)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:5790` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `AcpmuxDirectClient` (1)

**Calls:**
- `ChatSource` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10678` | Self: 0.0% (0us) | Total: 0.1% (28.9ms) | Samples: 0

**Called by:**
- `reduce` (26)

**Calls:**
- `delete` (25)
- `delete` (1)

### `isWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1787` | Self: 0.0% (0us) | Total: 0.0% (889us) | Samples: 0

**Called by:**
- `repliesIn` (1)

**Calls:**
- `some` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11927` | Self: 0.0% (0us) | Total: 0.0% (11.6ms) | Samples: 0

**Called by:**
- `emit` (10)

**Calls:**
- `publishedSubagentViews` (10)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2665` | Self: 0.0% (0us) | Total: 0.0% (3.5ms) | Samples: 0

**Called by:**
- `shapedTurn` (3)

**Calls:**
- `some` (3)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:915` | Self: 0.0% (0us) | Total: 0.0% (13.1ms) | Samples: 0

**Called by:**
- `emitNow` (12)

**Calls:**
- `publishRowSeq` (12)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:850` | Self: 0.0% (0us) | Total: 0.1% (20.2ms) | Samples: 0

**Called by:**
- `(module)` (18)

**Calls:**
- `tool` (10)
- `tool` (6)
- `tool` (2)

### `notedLiveShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3675` | Self: 0.0% (0us) | Total: 0.9% (192.7ms) | Samples: 0

**Called by:**
- `shapedTurn` (175)

**Calls:**
- `(anonymous)` (175)

### `landSteer`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11425` | Self: 0.0% (0us) | Total: 0.0% (16.5ms) | Samples: 0

**Called by:**
- `reduceEvent` (6)
- `reduceEvent` (5)
- `reduceEvent` (3)
- `reduceEvent` (1)

**Calls:**
- `filter` (15)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10664` | Self: 0.0% (0us) | Total: 0.3% (61.8ms) | Samples: 0

**Called by:**
- `reduce` (56)

**Calls:**
- `settleCompactions` (56)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:441` | Self: 0.0% (0us) | Total: 0.0% (1.3ms) | Samples: 0

**Called by:**
- `incomingPrompt` (1)

**Calls:**
- `cloneObject` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10486` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `recordedAgentText` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9958` | Self: 0.0% (0us) | Total: 0.0% (4.4ms) | Samples: 0

**Called by:**
- `reduce` (4)

**Calls:**
- `backgroundTask` (2)
- `backgroundTask` (1)
- `backgroundTask` (1)

### `foldSegments`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1958` | Self: 0.0% (0us) | Total: 0.0% (8.0ms) | Samples: 0

**Called by:**
- `shapeTurn` (7)

**Calls:**
- `some` (6)
- `startsFold` (1)

### `createSimulation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:250` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `(module)` (1)

**Calls:**
- `isTurnPrompt` (1)

### `isReceivedLine`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2148` | Self: 0.0% (0us) | Total: 0.0% (4.0ms) | Samples: 0

**Called by:**
- `isAgentPrompt` (4)

**Calls:**
- `isLineRow` (2)
- `isLineRow` (1)
- `isIncomingRunLine` (1)

### `livesUnderHeader`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4147` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (2)

**Calls:**
- `experimentArm` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2536` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `every` (1)

### `foldSegments`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1967` | Self: 0.0% (0us) | Total: 0.0% (11.9ms) | Samples: 0

**Called by:**
- `shapeTurn` (11)

**Calls:**
- `map` (11)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10738` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `copyDataProperties` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10490` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `copyDataProperties` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10941` | Self: 0.0% (0us) | Total: 0.0% (5.5ms) | Samples: 0

**Called by:**
- `reduce` (5)

**Calls:**
- `landSteer` (5)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2781` | Self: 0.0% (0us) | Total: 0.0% (18.2ms) | Samples: 0

**Called by:**
- `flatIntoArrayWithCallback` (17)

**Calls:**
- `renderRows` (17)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2908` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `notedLiveShape` (1)

**Calls:**
- `isFailed` (1)

### `rowEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2949` | Self: 0.0% (0us) | Total: 0.0% (4.2ms) | Samples: 0

**Called by:**
- `layoutConversation` (2)
- `layoutConversation` (1)
- `layoutConversation` (1)

**Calls:**
- `keepsReplyRoom` (3)
- `keepsReplyRoom` (1)

### `firstDateUnchanged`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:597` | Self: 0.0% (0us) | Total: 0.0% (16.2ms) | Samples: 0

**Called by:**
- `turnViewFrom` (12)
- `turnViewFrom` (2)

**Calls:**
- `showsTimestamp` (14)

### `turnArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1376` | Self: 0.0% (0us) | Total: 0.0% (4.2ms) | Samples: 0

**Called by:**
- `turnViewFrom` (4)

**Calls:**
- `experimentArm` (2)
- `experimentArm` (2)

### `earlierRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4831` | Self: 0.0% (0us) | Total: 0.0% (12.3ms) | Samples: 0

**Called by:**
- `liveFoldHidesWork` (11)

**Calls:**
- `flatIntoArrayWithCallback` (7)
- `withoutDrafts` (3)
- `flatMap` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10355` | Self: 0.0% (0us) | Total: 0.0% (3.3ms) | Samples: 0

**Called by:**
- `reduce` (3)

**Calls:**
- `offersShown` (2)
- `offersShown` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1488` | Self: 0.0% (0us) | Total: 0.0% (7.8ms) | Samples: 0

**Called by:**
- `turnViewFrom` (7)

**Calls:**
- `foldsInOrder` (7)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11911` | Self: 0.0% (0us) | Total: 0.0% (5.5ms) | Samples: 0

**Called by:**
- `emit` (5)

**Calls:**
- `takeChangedProgress` (3)
- `takeChangedProgress` (2)

### `liveShellLabel`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4726` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `codexLiveTurn` (1)

**Calls:**
- `currentLanguage` (1)

### `turnFoldStyle`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:70` | Self: 0.0% (0us) | Total: 0.0% (2.9ms) | Samples: 0

**Called by:**
- `turnArms` (2)
- `shapeTurn` (1)

**Calls:**
- `claudeInPlace` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10531` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `promptRoot` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10433` | Self: 0.0% (0us) | Total: 0.0% (7.7ms) | Samples: 0

**Called by:**
- `reduce` (7)

**Calls:**
- `landSteer` (6)
- `landSteer` (1)

### `member`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:65` | Self: 0.0% (0us) | Total: 0.0% (8.4ms) | Samples: 0

**Called by:**
- `joins` (8)

**Calls:**
- `get` (7)
- `get` (1)

### `startsSession`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1415` | Self: 0.0% (0us) | Total: 0.0% (4.3ms) | Samples: 0

**Called by:**
- `reduce` (4)

**Calls:**
- `some` (4)

### `compound`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:132` | Self: 0.0% (0us) | Total: 0.0% (8.3ms) | Samples: 0

**Called by:**
- `list` (8)

**Calls:**
- `every` (8)

### `startsFold`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1914` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `foldSegments` (1)

**Calls:**
- `splitsFold` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2891` | Self: 0.0% (0us) | Total: 0.0% (5.7ms) | Samples: 0

**Called by:**
- `shapedTurn` (5)

**Calls:**
- `turnChangedFiles` (2)
- `turnChangedFiles` (2)
- `turnChangedFiles` (1)

### `withSender`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:391` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `senderRecord` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4193` | Self: 0.0% (0us) | Total: 0.0% (11.5ms) | Samples: 0

**Called by:**
- `advance` (11)

**Calls:**
- `transcriptLineRow` (11)

### `withoutHatEnds`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:157` | Self: 0.0% (0us) | Total: 0.0% (3.2ms) | Samples: 0

**Called by:**
- `foldBackgroundRuns` (3)

**Calls:**
- `some` (3)

### `isAgentPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2154` | Self: 0.0% (0us) | Total: 0.0% (4.0ms) | Samples: 0

**Called by:**
- `shapedTurn` (2)
- `shapedTurn` (1)
- `shapeTurn` (1)

**Calls:**
- `isReceivedLine` (4)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:282` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `endsWith` (1)

### `withoutWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:171` | Self: 0.0% (0us) | Total: 0.0% (9.4ms) | Samples: 0

**Called by:**
- `shapeTurn` (8)

**Calls:**
- `some` (8)

### `provenanceNotice`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:195` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `promptOf` (1)

**Calls:**
- `isSystemSender` (1)

### `liveWait`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4633` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `codexLiveTurn` (1)

**Calls:**
- `commandSaid` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10665` | Self: 0.0% (0us) | Total: 0.0% (7.1ms) | Samples: 0

**Called by:**
- `reduce` (6)

**Calls:**
- `landSteer` (5)
- `landSteer` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10282` | Self: 0.0% (0us) | Total: 0.0% (972us) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `autoResumeAttempt` (1)

### `markBackgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11172` | Self: 0.0% (0us) | Total: 0.0% (13.2ms) | Samples: 0

**Called by:**
- `reduceEvent` (13)

**Calls:**
- `set` (12)
- `set` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11956` | Self: 0.0% (0us) | Total: 0.0% (3.3ms) | Samples: 0

**Called by:**
- `emit` (3)

**Calls:**
- `copyDataProperties` (3)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2461` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `nextStepAsk` (1)

### `afterHead`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/relayEnvelope.ts:69` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `withoutRelayLabelOfMessage` (2)

**Calls:**
- `exec` (2)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:855` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `(module)` (1)

**Calls:**
- `compaction` (1)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:323` | Self: 0.0% (0us) | Total: 35.8% (7.09s) | Samples: 0

**Called by:**
- `(module)` (6415)

**Calls:**
- `seekReplay` (3473)
- `seekReplay` (2933)
- `seekReplay` (9)

### `foldSegments`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1946` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `shapeTurn` (1)

**Calls:**
- `filter` (1)

### `reduceLiveState`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9341` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `cloneObject` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10367` | Self: 0.0% (0us) | Total: 0.0% (2.4ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `recordedPromptParts` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2436` | Self: 0.0% (0us) | Total: 0.0% (3.7ms) | Samples: 0

**Called by:**
- `notedLiveShape` (2)
- `shapedTurn` (1)

**Calls:**
- `find` (3)

### `(anonymous)`
`/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-26990c5760/real/webviews/node_modules/react/index.js:6` | Self: 0.0% (0us) | Total: 0.5% (111.2ms) | Samples: 0

**Calls:**
- `bound require` (1)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4866` | Self: 0.0% (0us) | Total: 0.0% (16.9ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (15)

**Calls:**
- `keepsRow` (13)
- `some` (2)

### `foldedRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:172` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `foldMessageRuns` (1)

**Calls:**
- `reduce` (1)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:303` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `(module)` (1)

**Calls:**
- `get` (1)

### `isFinalAnswer`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1871` | Self: 0.0% (0us) | Total: 0.0% (17.7ms) | Samples: 0

**Called by:**
- `(anonymous)` (11)
- `find` (5)

**Calls:**
- `isReply` (16)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2610` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `receivedAgentMessages` (1)

### `headsIncomingTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1937` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `gridMark` (2)

**Calls:**
- `isOwnTurnLine` (2)

### `createSimulation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:249` | Self: 0.0% (0us) | Total: 0.0% (4.1ms) | Samples: 0

**Called by:**
- `(module)` (4)

**Calls:**
- `sort` (4)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:858` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `(module)` (1)

**Calls:**
- `turnEnd` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2933` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `copyDataProperties` (1)

### `subsessionCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/subsessionCalls.ts:71` | Self: 0.0% (0us) | Total: 0.2% (42.3ms) | Samples: 0

**Called by:**
- `startOf` (38)

**Calls:**
- `mcpCall` (30)
- `mcpCall` (7)
- `mcpCall` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2928` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `notedLiveShape` (2)

**Calls:**
- `copyDataProperties` (2)

### `unsentTaken`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:13259` | Self: 0.0% (0us) | Total: 0.0% (14.8ms) | Samples: 0

**Called by:**
- `reduceEvent` (14)

**Calls:**
- `promptRecorded` (5)
- `promptRecorded` (5)
- `promptRecorded` (4)

### `foldBackgroundTurns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts:180` | Self: 0.0% (0us) | Total: 0.0% (3.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (3)

**Calls:**
- `some` (3)

### `turnCopyParts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:39` | Self: 0.0% (0us) | Total: 0.0% (5.1ms) | Samples: 0

**Called by:**
- `shapeTurn` (5)

**Calls:**
- `filter` (5)

### `turnTotals`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11277` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `max` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10648` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `some` (2)

### `incomingPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:364` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `reduceEvent` (2)

**Calls:**
- `withoutRelayLabelOfMessage` (2)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:931` | Self: 0.0% (0us) | Total: 0.0% (4.1ms) | Samples: 0

**Called by:**
- `emitNow` (4)

**Calls:**
- `markTranscriptSummaryVersion` (4)

### `rowEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2948` | Self: 0.0% (0us) | Total: 0.0% (8.3ms) | Samples: 0

**Called by:**
- `layoutConversation` (7)
- `layoutConversation` (1)

**Calls:**
- `footerEdge` (4)
- `footerEdge` (2)
- `footerEdge` (1)
- `footerEdge` (1)

### `isEdit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:359` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `filter` (2)

**Calls:**
- `some` (2)

### `(module)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/perf.ts:703` | Self: 0.0% (0us) | Total: 0.0% (953us) | Samples: 0

**Calls:**
- `AcpmuxPerf` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:641` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `advance` (1)

**Calls:**
- `copyDataProperties` (1)

### `turnArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1378` | Self: 0.0% (0us) | Total: 0.0% (1.9ms) | Samples: 0

**Called by:**
- `turnViewFrom` (2)

**Calls:**
- `experimentArm` (2)

### `latestRunSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4922` | Self: 0.0% (0us) | Total: 0.0% (5.6ms) | Samples: 0

**Called by:**
- `liveFoldHidesWork` (5)

**Calls:**
- `steps` (5)

### `turnArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1377` | Self: 0.0% (0us) | Total: 0.0% (11.2ms) | Samples: 0

**Called by:**
- `turnViewFrom` (10)

**Calls:**
- `experimentArm` (9)
- `experimentArm` (1)

### `isLineRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2866` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `isReceivedLine` (2)

**Calls:**
- `isIncomingRunLine` (2)

### `withSender`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:392` | Self: 0.0% (0us) | Total: 0.0% (995us) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `bareSender` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10324` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `some` (1)

### `footerEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2956` | Self: 0.0% (0us) | Total: 0.0% (4.2ms) | Samples: 0

**Called by:**
- `rowEdge` (4)

**Calls:**
- `isContinuationFooter` (3)
- `isContinuationFooter` (1)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:432` | Self: 0.0% (0us) | Total: 0.0% (2.9ms) | Samples: 0

**Called by:**
- `runIn` (3)

**Calls:**
- `end` (2)
- `end` (1)

### `resultTokenSplit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/tokenSplit.ts:83` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `copyDataProperties` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10909` | Self: 0.0% (0us) | Total: 0.3% (76.2ms) | Samples: 0

**Called by:**
- `reduce` (69)

**Calls:**
- `delete` (39)
- `delete` (16)
- `delete` (5)
- `delete` (4)
- `delete` (2)
- `delete` (1)
- `delete` (1)
- `delete` (1)

### `lineCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4694` | Self: 0.0% (0us) | Total: 0.0% (4.5ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (4)

**Calls:**
- `runningCall` (3)
- `runningCall` (1)

### `reduce`
`[native code]` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `foldedRun` (1)

**Calls:**
- `(anonymous)` (1)

### `readComposerStatus`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/composerStatusModel.ts:203` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `publishedSummary` (2)

**Calls:**
- `record` (2)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:335` | Self: 0.0% (0us) | Total: 0.1% (32.5ms) | Samples: 0

**Called by:**
- `reduceEvent` (12)
- `reduceEvent` (9)
- `reduceEvent` (2)
- `endAssistantSegment` (2)
- `reduceEvent` (2)
- `reduceEvent` (1)
- `reduceEvent` (1)

**Calls:**
- `note` (29)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4172` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `findIndex` (2)

**Calls:**
- `turnHeaderId` (2)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:795` | Self: 0.0% (0us) | Total: 0.0% (12.8ms) | Samples: 0

**Called by:**
- `advance` (12)

**Calls:**
- `retryTargetAt` (12)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1787` | Self: 0.0% (0us) | Total: 0.0% (2.8ms) | Samples: 0

**Called by:**
- `some` (3)

**Calls:**
- `renderCall` (2)
- `renderCall` (1)

### `relayEnvelope`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/relayEnvelope.ts:38` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `incomingPrompt` (1)

**Calls:**
- `indexOf` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10478` | Self: 0.0% (0us) | Total: 0.0% (1.9ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `sentByChief` (1)
- `copyDataProperties` (1)

### `fold`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1724` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `shapedTurn` (2)

**Calls:**
- `findIndex` (2)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1452` | Self: 0.0% (0us) | Total: 0.0% (3.2ms) | Samples: 0

**Called by:**
- `turnViewFrom` (3)

**Calls:**
- `foldBackgroundTurns` (3)

### `headsIncomingTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1942` | Self: 0.0% (0us) | Total: 0.0% (3.1ms) | Samples: 0

**Called by:**
- `gridMark` (3)

**Calls:**
- `isOwnTurnLine` (3)

### `isWorkNarration`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5009` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `isTakeaway` (2)

**Calls:**
- `filter` (2)

### `bareSender`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/senderIdentity.ts:41` | Self: 0.0% (0us) | Total: 0.0% (995us) | Samples: 0

**Called by:**
- `withSender` (1)

**Calls:**
- `replace` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3963` | Self: 0.0% (0us) | Total: 0.0% (17.3ms) | Samples: 0

**Called by:**
- `shapeLiveTurn` (15)

**Calls:**
- `turnHeaderId` (15)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:193` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `shellCommand` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10884` | Self: 0.0% (0us) | Total: 0.1% (32.5ms) | Samples: 0

**Called by:**
- `reduce` (30)

**Calls:**
- `set` (17)
- `set` (5)
- `set` (3)
- `set` (2)
- `set` (2)
- `set` (1)

### `turnClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4196` | Self: 0.0% (0us) | Total: 0.0% (2.9ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (3)

**Calls:**
- `hasTimestamp` (3)

### `drawsNoWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5151` | Self: 0.0% (0us) | Total: 0.0% (1.9ms) | Samples: 0

**Called by:**
- `(anonymous)` (2)

**Calls:**
- `onlyQuietThoughts` (2)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3923` | Self: 0.0% (0us) | Total: 0.0% (7.0ms) | Samples: 0

**Called by:**
- `shapeLiveTurn` (6)

**Calls:**
- `experimentArm` (6)

### `reduceRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:435` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `noteNotRun` (1)

### `liveWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3848` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `shapeLiveTurn` (1)

**Calls:**
- `isWrapUp` (1)

### `think`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4562` | Self: 0.0% (0us) | Total: 0.0% (7.9ms) | Samples: 0

**Called by:**
- `liveClock` (7)

**Calls:**
- `dated` (7)

### `liveStepGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:91` | Self: 0.0% (0us) | Total: 0.0% (5.2ms) | Samples: 0

**Called by:**
- `transcriptGap` (5)

**Calls:**
- `gridLength` (3)
- `liveGapLook` (2)

### `showsTimestamp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts:33` | Self: 0.0% (0us) | Total: 0.1% (20.3ms) | Samples: 0

**Called by:**
- `firstDateUnchanged` (14)
- `turnViewFrom` (4)

**Calls:**
- `hasTimestamp` (17)
- `hasTimestamp` (1)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:930` | Self: 0.0% (0us) | Total: 0.0% (5.7ms) | Samples: 0

**Called by:**
- `emitNow` (5)

**Calls:**
- `markPullRequestCommandVersion` (5)

### `shows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4861` | Self: 0.0% (0us) | Total: 0.0% (17.1ms) | Samples: 0

**Called by:**
- `liveFoldHidesWork` (13)
- `some` (2)

**Calls:**
- `hidesEveryCall` (14)
- `hidesEveryCall` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1496` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `turnViewFrom` (2)

**Calls:**
- `endedBackgroundTurns` (2)

### `dated`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4553` | Self: 0.0% (0us) | Total: 0.2% (46.2ms) | Samples: 0

**Called by:**
- `note` (26)
- `think` (9)
- `think` (7)

**Calls:**
- `hasTimestamp` (42)

### `fromAgent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:328` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `incomingPrompt` (1)

**Calls:**
- `ownerRecord` (1)

### `readMember`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:82` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `member` (1)

**Calls:**
- `isReceivedLine` (1)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:849` | Self: 0.0% (0us) | Total: 0.0% (17.4ms) | Samples: 0

**Called by:**
- `(module)` (14)

**Calls:**
- `think` (14)

### `require`
`[native code]` | Self: 0.0% (0us) | Total: 0.5% (111.2ms) | Samples: 0

**Called by:**
- `bound require` (1)

**Calls:**
- `anonymous` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10808` | Self: 0.0% (0us) | Total: 0.0% (4.5ms) | Samples: 0

**Called by:**
- `reduce` (4)

**Calls:**
- `markAgent` (3)
- `markAgent` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1534` | Self: 0.0% (0us) | Total: 0.0% (5.5ms) | Samples: 0

**Called by:**
- `turnViewFrom` (5)

**Calls:**
- `findIndex` (3)
- `isAgentPrompt` (1)
- `isAgentPrompt` (1)

### `isTakeaway`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4998` | Self: 0.0% (0us) | Total: 0.1% (27.5ms) | Samples: 0

**Called by:**
- `answerAt` (21)
- `repliesIn` (4)

**Calls:**
- `isWorkNarration` (9)
- `isWorkNarration` (8)
- `isWorkNarration` (3)
- `isWorkNarration` (2)
- `every` (2)
- `isWorkNarration` (1)

### `githubConnectNeed`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/githubConnect.ts:186` | Self: 0.0% (0us) | Total: 0.0% (975us) | Samples: 0

**Called by:**
- `shapeTurn` (1)

**Calls:**
- `settingsAskCall` (1)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11717` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `emitNow` (1)

**Calls:**
- `summaryExtraFolders` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2398` | Self: 0.0% (0us) | Total: 0.0% (5.3ms) | Samples: 0

**Called by:**
- `shapedTurn` (3)
- `notedLiveShape` (2)

**Calls:**
- `lastWrapUp` (3)
- `lastWrapUp` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10480` | Self: 0.0% (0us) | Total: 0.0% (3.0ms) | Samples: 0

**Called by:**
- `reduce` (3)

**Calls:**
- `cliHost` (3)

### `(module)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:87` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Calls:**
- `boxLength` (1)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:856` | Self: 0.0% (0us) | Total: 0.0% (3.1ms) | Samples: 0

**Called by:**
- `(module)` (3)

**Calls:**
- `background` (2)
- `background` (1)

### `shape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4946` | Self: 0.0% (0us) | Total: 0.1% (25.7ms) | Samples: 0

**Called by:**
- `codexRuns` (23)

**Calls:**
- `keepsRow` (22)
- `some` (1)

### `(module)`
`/tmp/ptb6prof/bench-advance.ts:2` | Self: 0.0% (0us) | Total: 0.6% (125.6ms) | Samples: 0

**Calls:**
- `importModule` (83)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10476` | Self: 0.0% (0us) | Total: 0.0% (3.2ms) | Samples: 0

**Called by:**
- `reduce` (3)

**Calls:**
- `copyDataProperties` (3)

### `namedFirst`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:911` | Self: 0.0% (0us) | Total: 0.0% (951us) | Samples: 0

**Called by:**
- `agentSigned` (1)

**Calls:**
- `exec` (1)

### `offersShown`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/offer/offersShown.ts:19` | Self: 0.0% (0us) | Total: 0.0% (13.2ms) | Samples: 0

**Called by:**
- `shownQueue` (10)
- `reduceEvent` (2)

**Calls:**
- `experimentArm` (7)
- `experimentArm` (5)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1528` | Self: 0.0% (0us) | Total: 0.0% (4.0ms) | Samples: 0

**Called by:**
- `turnViewFrom` (4)

**Calls:**
- `fold` (2)
- `isAgentPrompt` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2897` | Self: 0.0% (0us) | Total: 0.1% (21.9ms) | Samples: 0

**Called by:**
- `shapedTurn` (15)
- `notedLiveShape` (5)

**Calls:**
- `turnCopyParts` (5)
- `turnCopyParts` (5)
- `turnCopyParts` (5)
- `turnCopyParts` (2)
- `turnCopyParts` (2)
- `turnCopyParts` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10647` | Self: 0.0% (0us) | Total: 0.1% (22.0ms) | Samples: 0

**Called by:**
- `reduce` (19)

**Calls:**
- `compactionRows` (10)
- `compactionRows` (8)
- `compactionRows` (1)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11737` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `emitNow` (1)

**Calls:**
- `usageLimitsOf` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2414` | Self: 0.0% (0us) | Total: 0.0% (2.3ms) | Samples: 0

**Called by:**
- `notedLiveShape` (1)
- `shapedTurn` (1)

**Calls:**
- `turnFoldStyle` (2)

### `provenanceNotice`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:196` | Self: 0.0% (0us) | Total: 0.0% (964us) | Samples: 0

**Called by:**
- `promptOf` (1)

**Calls:**
- `cloneObject` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:954` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `advance` (1)

**Calls:**
- `isFailed` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2722` | Self: 0.0% (0us) | Total: 0.0% (4.6ms) | Samples: 0

**Called by:**
- `notedLiveShape` (2)
- `shapedTurn` (2)

**Calls:**
- `copyDataProperties` (4)

### `say`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:321` | Self: 0.0% (0us) | Total: 0.0% (14.7ms) | Samples: 0

**Called by:**
- `longRun` (10)
- `longRun` (1)

**Calls:**
- `forEach` (11)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:929` | Self: 0.0% (0us) | Total: 0.0% (7.6ms) | Samples: 0

**Called by:**
- `emitNow` (7)

**Calls:**
- `markPullRequestActivityVersion` (7)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10677` | Self: 0.0% (0us) | Total: 0.0% (13.6ms) | Samples: 0

**Called by:**
- `reduce` (12)

**Calls:**
- `pauseAssistantSegment` (10)
- `pauseAssistantSegment` (1)
- `pauseAssistantSegment` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2704` | Self: 0.0% (0us) | Total: 0.0% (15.1ms) | Samples: 0

**Called by:**
- `shapedTurn` (8)
- `notedLiveShape` (6)

**Calls:**
- `workKey` (8)
- `workKey` (3)
- `workKey` (2)
- `workKey` (1)

### `rowGridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2022` | Self: 0.0% (0us) | Total: 0.0% (3.1ms) | Samples: 0

**Called by:**
- `gridMark` (3)

**Calls:**
- `isLiveStep` (2)
- `isStatusKind` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2931` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `copyDataProperties` (1)

### `emit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11612` | Self: 0.0% (0us) | Total: 0.0% (18.8ms) | Samples: 0

**Called by:**
- `seekReplay` (17)

**Calls:**
- `pageShown` (17)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11884` | Self: 0.0% (0us) | Total: 0.0% (3.3ms) | Samples: 0

**Called by:**
- `emit` (3)

**Calls:**
- `observeWorking` (2)
- `observeWorking` (1)

### `toolDiffs`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:31` | Self: 0.0% (0us) | Total: 0.0% (4.0ms) | Samples: 0

**Called by:**
- `mergeToolItem` (4)

**Calls:**
- `filter` (4)

### `footerEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2958` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `rowEdge` (1)

**Calls:**
- `isLastFooter` (1)

### `resultTokenSplit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/tokenSplit.ts:80` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `inputIsFresh` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2496` | Self: 0.0% (0us) | Total: 0.0% (5.8ms) | Samples: 0

**Called by:**
- `shapedTurn` (3)
- `notedLiveShape` (2)

**Calls:**
- `steerDialogueIn` (3)
- `steerDialogueIn` (1)
- `steerDialogueIn` (1)

### `AcpmuxDirectClient`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2064` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `replay` (2)

**Calls:**
- `(anonymous)` (1)
- `(anonymous)` (1)

### `workedHeadGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:274` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `layoutConversation` (1)

**Calls:**
- `rowGapLook` (1)

### `withoutRelayLabelOfMessage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/relayEnvelope.ts:98` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `incomingPrompt` (2)

**Calls:**
- `afterHead` (2)

### `nextSeq`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:944` | Self: 0.0% (0us) | Total: 0.9% (191.2ms) | Samples: 0

**Called by:**
- `sorted` (173)

**Calls:**
- `with` (131)
- `with` (28)
- `with` (12)
- `with` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2887` | Self: 0.0% (0us) | Total: 0.0% (3.4ms) | Samples: 0

**Called by:**
- `shapedTurn` (2)
- `notedLiveShape` (1)

**Calls:**
- `isFailed` (3)

### `rowFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:423` | Self: 0.0% (0us) | Total: 1.0% (209.7ms) | Samples: 0

**Called by:**
- `pullRequestRowKey` (191)

**Calls:**
- `activityFindings` (161)
- `activityFindings` (13)
- `activityFindings` (11)
- `activityFindings` (4)
- `activityFindings` (1)
- `activityFindings` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2901` | Self: 0.0% (0us) | Total: 0.0% (3.1ms) | Samples: 0

**Called by:**
- `shapedTurn` (3)

**Calls:**
- `githubConnectNeed` (2)
- `githubConnectNeed` (1)

### `noticeOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:81` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `appendLaneNotice` (2)

**Calls:**
- `laneNotice` (1)
- `laneNotice` (1)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:309` | Self: 0.0% (0us) | Total: 0.1% (19.9ms) | Samples: 0

**Called by:**
- `reduceEvent` (10)
- `reduceEvent` (4)
- `reduceEvent` (2)
- `reduceEvent` (2)

**Calls:**
- `putOrder` (18)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:581` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `incomingPrompt` (1)

**Calls:**
- `ownerRecord` (1)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11696` | Self: 0.0% (0us) | Total: 0.0% (3.2ms) | Samples: 0

**Called by:**
- `emitNow` (3)

**Calls:**
- `sameUsageStats` (3)

### `out`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2570` | Self: 0.0% (0us) | Total: 0.0% (4.7ms) | Samples: 0

**Called by:**
- `(anonymous)` (4)

**Calls:**
- `some` (4)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11043` | Self: 0.0% (0us) | Total: 0.0% (4.8ms) | Samples: 0

**Called by:**
- `reduce` (4)

**Calls:**
- `backgroundTask` (3)
- `backgroundTask` (1)

### `openBefore`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/backgroundSpans.ts:73` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `openBackgroundsBefore` (1)

**Calls:**
- `filter` (1)

### `replace`
`/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-26990c5760/real/webviews/node_modules/marked/lib/marked.esm.js:13` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `(module)` (1)

**Calls:**
- `replace` (1)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:558` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `incomingPrompt` (2)

**Calls:**
- `provenanceNotice` (1)
- `provenanceNotice` (1)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:166` | Self: 0.0% (0us) | Total: 0.0% (3.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (2)
- `(anonymous)` (1)

**Calls:**
- `withoutHatEnds` (3)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:557` | Self: 0.0% (0us) | Total: 0.0% (5.3ms) | Samples: 0

**Called by:**
- `reduceEvent` (5)

**Calls:**
- `dropOrdered` (2)
- `dropOrdered` (2)
- `dropOrdered` (1)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:846` | Self: 0.0% (0us) | Total: 0.0% (3.5ms) | Samples: 0

**Called by:**
- `(module)` (3)

**Calls:**
- `prompt` (1)
- `prompt` (1)
- `record` (1)

### `agentSigned`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:956` | Self: 0.0% (0us) | Total: 0.0% (1.3ms) | Samples: 0

**Called by:**
- `promptOf` (1)

**Calls:**
- `labelledFirst` (1)

### `agentSigned`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:960` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `promptOf` (1)

**Calls:**
- `exec` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:194` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `callDescription` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10776` | Self: 0.0% (0us) | Total: 0.0% (2.4ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `commandsFromUpdate` (2)

### `createSimulation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:243` | Self: 0.0% (0us) | Total: 0.0% (8.6ms) | Samples: 0

**Called by:**
- `(module)` (8)

**Calls:**
- `Map` (5)
- `map` (3)

### `note`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4555` | Self: 0.0% (0us) | Total: 0.1% (28.7ms) | Samples: 0

**Called by:**
- `liveClock` (11)
- `liveClock` (9)
- `liveClock` (7)

**Calls:**
- `dated` (26)
- `hasTimestamp` (1)

### `noticeBody`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:217` | Self: 0.0% (0us) | Total: 0.0% (985us) | Samples: 0

**Called by:**
- `promptOf` (1)

**Calls:**
- `split` (1)

### `nextDrawnRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2874` | Self: 0.0% (0us) | Total: 0.0% (15.1ms) | Samples: 0

**Called by:**
- `layoutConversation` (11)
- `layoutConversation` (2)

**Calls:**
- `drawsNothing` (13)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11759` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `emitNow` (1)

**Calls:**
- `copyDataProperties` (1)

### `livesUnderHeader`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4148` | Self: 0.0% (0us) | Total: 0.0% (3.0ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (3)

**Calls:**
- `some` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:831` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `advance` (1)

**Calls:**
- `filter` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:325` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `forEach` (2)

**Calls:**
- `record` (1)
- `record` (1)

### `tool`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:478` | Self: 0.0% (0us) | Total: 0.0% (7.0ms) | Samples: 0

**Called by:**
- `longRun` (6)

**Calls:**
- `update` (6)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4438` | Self: 0.0% (0us) | Total: 0.0% (10.8ms) | Samples: 0

**Called by:**
- `advance` (10)

**Calls:**
- `finish` (8)
- `finish` (2)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11761` | Self: 0.0% (0us) | Total: 0.0% (3.3ms) | Samples: 0

**Called by:**
- `emitNow` (3)

**Calls:**
- `copyDataProperties` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:723` | Self: 0.0% (0us) | Total: 1.8% (374.5ms) | Samples: 0

**Called by:**
- `advance` (337)

**Calls:**
- `slice` (337)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12016` | Self: 0.0% (0us) | Total: 0.0% (2.3ms) | Samples: 0

**Called by:**
- `emit` (2)

**Calls:**
- `listGrouped` (2)

### `backgroundTask`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:106` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `isInteger` (1)

### `shownNoticeBody`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:74` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `promptOf` (1)

**Calls:**
- `saysTitle` (1)

### `settleNextSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1135` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `turnViewFrom` (1)

**Calls:**
- `Set` (1)

### `createSimulation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:255` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `(module)` (1)

**Calls:**
- `endsTurn` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10721` | Self: 0.0% (0us) | Total: 0.0% (7.7ms) | Samples: 0

**Called by:**
- `reduce` (7)

**Calls:**
- `turnTotals` (2)
- `copyDataProperties` (2)
- `turnTotals` (2)
- `turnTotals` (1)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:859` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `(module)` (1)

**Calls:**
- `backgroundEnds` (1)

### `citeBackground`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9479` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `reduceEvent` (2)

**Calls:**
- `copyDataProperties` (2)

### `gridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1900` | Self: 0.0% (0us) | Total: 0.0% (9.8ms) | Samples: 0

**Called by:**
- `layoutConversation` (9)

**Calls:**
- `noticeUnderFooter` (6)
- `wokenUnderFooter` (2)
- `wokenUnderFooter` (1)

### `keepsReplyRoom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2735` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `rowEdge` (1)

**Calls:**
- `isBeforeFooter` (1)

### `list`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:27` | Self: 0.0% (0us) | Total: 0.1% (31.7ms) | Samples: 0

**Called by:**
- `shellCommands` (31)

**Calls:**
- `compound` (9)
- `compound` (8)
- `compound` (5)
- `compound` (4)
- `compound` (3)
- `compound` (1)
- `compound` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1446` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `filter` (1)

**Calls:**
- `hidesContinuedSummary` (1)

### `transcriptGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:345` | Self: 0.0% (0us) | Total: 0.0% (6.2ms) | Samples: 0

**Called by:**
- `layoutConversation` (6)

**Calls:**
- `workedHeadGap` (6)

### `currentLanguage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts:79` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `liveShellLabel` (1)

**Calls:**
- `followWindow` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2488` | Self: 0.0% (0us) | Total: 0.0% (10.4ms) | Samples: 0

**Called by:**
- `shapedTurn` (5)
- `notedLiveShape` (4)

**Calls:**
- `experimentArm` (7)
- `experimentArm` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11032` | Self: 0.0% (0us) | Total: 0.0% (950us) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `copyDataProperties` (1)

### `openBackgroundsBefore`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:175` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `promptEndsBackground` (1)

**Calls:**
- `openBefore` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11046` | Self: 0.0% (0us) | Total: 10.9% (2.17s) | Samples: 0

**Called by:**
- `reduce` (1965)

**Calls:**
- `markBackgroundCall` (1940)
- `markBackgroundCall` (13)
- `markBackgroundCall` (4)
- `markBackgroundCall` (3)
- `markBackgroundCall` (2)
- `markBackgroundCall` (2)
- `markBackgroundCall` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10314` | Self: 0.0% (0us) | Total: 0.0% (2.3ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `settleOptimisticPrompt` (2)

### `isVisiblyEmptyMessage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:47` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `isBareAgentText` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11088` | Self: 0.0% (0us) | Total: 0.0% (4.2ms) | Samples: 0

**Called by:**
- `reduce` (4)

**Calls:**
- `compactionRows` (3)
- `compactionRows` (1)

### `latestRunSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4916` | Self: 0.0% (0us) | Total: 0.0% (4.4ms) | Samples: 0

**Called by:**
- `liveFoldHidesWork` (4)

**Calls:**
- `isQuietThought` (4)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:202` | Self: 0.0% (0us) | Total: 0.1% (27.9ms) | Samples: 0

**Called by:**
- `cachedToolFindings` (25)

**Calls:**
- `filter` (25)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10509` | Self: 0.0% (0us) | Total: 0.0% (3.4ms) | Samples: 0

**Called by:**
- `reduce` (3)

**Calls:**
- `pasteRanges` (3)

### `showsTimestamp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts:31` | Self: 0.0% (0us) | Total: 0.0% (5.4ms) | Samples: 0

**Called by:**
- `turnViewFrom` (5)

**Calls:**
- `hasTimestamp` (5)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4873` | Self: 0.0% (0us) | Total: 0.0% (6.6ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (6)

**Calls:**
- `some` (6)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10700` | Self: 0.0% (0us) | Total: 0.0% (4.6ms) | Samples: 0

**Called by:**
- `reduce` (4)

**Calls:**
- `resultTokenSplit` (1)
- `resultTokenSplit` (1)
- `resultTokenSplit` (1)
- `resultTokenSplit` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:3459` | Self: 0.0% (0us) | Total: 0.0% (1.9ms) | Samples: 0

**Called by:**
- `every` (2)

**Calls:**
- `isQuietThought` (2)

### `(module)`
`/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-26990c5760/real/webviews/node_modules/marked/lib/marked.esm.js:14` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Calls:**
- `replace` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10527` | Self: 0.0% (0us) | Total: 0.0% (3.2ms) | Samples: 0

**Called by:**
- `reduce` (3)

**Calls:**
- `setDelivery` (3)

### `paneLanguage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts:50` | Self: 0.0% (0us) | Total: 0.2% (42.2ms) | Samples: 0

**Called by:**
- `(module)` (1)

**Calls:**
- `navigatorLanguages` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10597` | Self: 0.0% (0us) | Total: 0.1% (21.3ms) | Samples: 0

**Called by:**
- `reduce` (19)

**Calls:**
- `settleCompactions` (19)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10371` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `isRetryContinuation` (1)

## Files

| Self% | Self | File |
|------:|-----:|------|
| 30.0% | 5.95s | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 15.9% | 3.16s | `[native code]` |
| 15.0% | 2.98s | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 13.4% | 2.65s | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 12.6% | 2.51s | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 1.6% | 332.8ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts` |
| 1.1% | 236.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 0.8% | 161.8ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.7% | 151.3ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts` |
| 0.7% | 148.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts` |
| 0.6% | 125.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.5% | 117.4ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` |
| 0.5% | 111.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.5% | 110.7ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts` |
| 0.5% | 101.9ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.4% | 98.3ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.4% | 84.9ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts` |
| 0.3% | 67.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts` |
| 0.2% | 46.4ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts` |
| 0.2% | 45.6ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts` |
| 0.2% | 42.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/pages/shared/appLanguage.ts` |
| 0.2% | 39.6ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowUpdates.ts` |
| 0.1% | 38.6ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts` |
| 0.1% | 38.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts` |
| 0.1% | 38.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts` |
| 0.1% | 35.3ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts` |
| 0.1% | 31.6ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` |
| 0.1% | 28.3ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts` |
| 0.1% | 23.7ms | `/tmp/ptb6prof/bench-advance.ts` |
| 0.1% | 20.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts` |
| 0.0% | 16.7ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts` |
| 0.0% | 16.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/hostSettings.ts` |
| 0.0% | 15.6ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts` |
| 0.0% | 14.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts` |
| 0.0% | 13.6ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/handedBack.ts` |
| 0.0% | 12.9ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/agentKey.ts` |
| 0.0% | 12.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 10.4ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/renderCall.ts` |
| 0.0% | 8.6ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts` |
| 0.0% | 8.4ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts` |
| 0.0% | 7.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts` |
| 0.0% | 7.4ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts` |
| 0.0% | 7.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts` |
| 0.0% | 6.9ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/walkthroughModel.ts` |
| 0.0% | 6.7ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts` |
| 0.0% | 6.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/wrapUp.ts` |
| 0.0% | 5.6ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentRows.ts` |
| 0.0% | 5.4ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/perf.ts` |
| 0.0% | 4.7ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/toolGroups.ts` |
| 0.0% | 4.4ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/hiddenTools.ts` |
| 0.0% | 3.3ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/tokenSplit.ts` |
| 0.0% | 3.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/usageStats.ts` |
| 0.0% | 3.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/githubConnect.ts` |
| 0.0% | 2.4ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/slashCommands.ts` |
| 0.0% | 2.3ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/needsYou/asks.ts` |
| 0.0% | 2.3ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/senderIdentity.ts` |
| 0.0% | 2.3ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/queue.ts` |
| 0.0% | 2.3ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts` |
| 0.0% | 2.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneReport.ts` |
| 0.0% | 2.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/bgDoneNotice.ts` |
| 0.0% | 2.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/composerStatusModel.ts` |
| 0.0% | 2.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/promptCollapse.ts` |
| 0.0% | 2.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/planScopeDriftStore.ts` |
| 0.0% | 2.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/transcriptLook.ts` |
| 0.0% | 1.9ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rows/chatSource.ts` |
| 0.0% | 1.9ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/goal.ts` |
| 0.0% | 1.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/offer/offersShown.ts` |
| 0.0% | 1.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts` |
| 0.0% | 1.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/nextStepAsk.ts` |
| 0.0% | 1.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/extraFolders.ts` |
| 0.0% | 1.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentPairs.ts` |
| 0.0% | 1.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/commandActions.ts` |
| 0.0% | 1.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/inlinePrompt.ts` |
| 0.0% | 1.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/usageLimits.ts` |
| 0.0% | 1.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/retryState.ts` |
| 0.0% | 1.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/permissionModes.ts` |
| 0.0% | 972us | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/autoResumeStatus.ts` |
| 0.0% | 942us | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/relayEnvelope.ts` |
