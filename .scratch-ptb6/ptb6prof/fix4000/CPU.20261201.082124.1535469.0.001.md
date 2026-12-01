# CPU Profile

| Duration | Samples | Interval | Functions |
|----------|---------|----------|----------|
| 18.02s | 15794 | 1.0ms | 1557 |

**Top 10:** `sorted` 10.9%, `turnViewFrom` 9.0%, `turnViewFrom` 6.3%, `slice` 5.7%, `freshLayoutArrays` 3.6%, `set` 3.5%, `freshLayoutArrays` 3.5%, `freshLayoutArrays` 3.3%, `turnViewFrom` 2.5%, `turnViewFrom` 2.3%

## Hot Functions (Self Time)

| Self% | Self | Total% | Total | Function | Location |
|------:|-----:|-------:|------:|----------|----------|
| 10.9% | 1.96s | 10.9% | 1.96s | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:913` |
| 9.0% | 1.63s | 9.1% | 1.64s | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:956` |
| 6.3% | 1.14s | 6.4% | 1.16s | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:720` |
| 5.7% | 1.04s | 5.7% | 1.04s | `slice` | `[native code]` |
| 3.6% | 653.3ms | 3.6% | 653.3ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4070` |
| 3.5% | 642.8ms | 3.5% | 642.8ms | `set` | `[native code]` |
| 3.5% | 640.5ms | 3.5% | 640.5ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4072` |
| 3.3% | 596.8ms | 3.3% | 596.8ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4073` |
| 2.5% | 451.6ms | 2.5% | 463.7ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:839` |
| 2.3% | 432.2ms | 2.4% | 433.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:791` |
| 2.1% | 388.0ms | 2.1% | 391.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:958` |
| 1.9% | 342.9ms | 1.9% | 342.9ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:793` |
| 1.5% | 277.2ms | 1.5% | 277.2ms | `copyDataProperties` | `[native code]` |
| 1.4% | 261.6ms | 1.4% | 261.6ms | `subarray` | `[native code]` |
| 1.2% | 224.0ms | 1.2% | 224.0ms | `(program)` | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/index.js:1` |
| 0.9% | 173.0ms | 1.7% | 321.5ms | `filter` | `[native code]` |
| 0.9% | 168.3ms | 0.9% | 168.3ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:54` |
| 0.6% | 120.6ms | 0.6% | 120.6ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4071` |
| 0.4% | 87.4ms | 0.7% | 132.7ms | `rowEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2946` |
| 0.4% | 80.4ms | 0.4% | 80.4ms | `Set` | `[native code]` |
| 0.4% | 76.5ms | 0.4% | 76.5ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:94` |
| 0.3% | 70.3ms | 1.0% | 180.7ms | `some` | `[native code]` |
| 0.3% | 69.5ms | 0.3% | 69.5ms | `withTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:69` |
| 0.3% | 67.1ms | 0.3% | 67.1ms | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.3% | 66.0ms | 0.3% | 66.0ms | `messageRunFoldLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:240` |
| 0.3% | 65.1ms | 0.5% | 98.0ms | `find` | `[native code]` |
| 0.3% | 60.2ms | 0.5% | 96.4ms | `hasTimestamp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/timestamps.ts:20` |
| 0.3% | 59.0ms | 0.3% | 59.0ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:622` |
| 0.3% | 58.9ms | 21.0% | 3.79s | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:347` |
| 0.2% | 53.7ms | 0.2% | 53.7ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:549` |
| 0.2% | 51.5ms | 0.5% | 96.5ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:212` |
| 0.2% | 51.0ms | 6.0% | 1.08s | `notedLiveShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3670` |
| 0.2% | 49.7ms | 0.2% | 49.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.2% | 48.0ms | 0.2% | 48.0ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:623` |
| 0.2% | 44.7ms | 0.2% | 53.9ms | `isBareAgentText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:22` |
| 0.2% | 41.2ms | 0.2% | 41.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1549` |
| 0.2% | 39.2ms | 0.2% | 39.2ms | `rowMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:230` |
| 0.2% | 38.1ms | 0.2% | 38.1ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1606` |
| 0.2% | 37.4ms | 0.2% | 37.4ms | `assign` | `[native code]` |
| 0.2% | 37.3ms | 0.2% | 37.3ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:47` |
| 0.2% | 36.1ms | 0.2% | 36.1ms | `Date` | `[native code]` |
| 0.1% | 35.2ms | 0.1% | 35.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1442` |
| 0.1% | 35.0ms | 0.1% | 36.0ms | `pageShown` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:18150` |
| 0.1% | 34.3ms | 0.1% | 34.3ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 0.1% | 32.9ms | 0.1% | 32.9ms | `parse` | `[native code]` |
| 0.1% | 32.6ms | 0.4% | 87.0ms | `agentKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/shared/agentKey.ts:4` |
| 0.1% | 32.5ms | 0.1% | 32.5ms | `noteNotRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:128` |
| 0.1% | 32.5ms | 0.4% | 78.1ms | `turnArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1375` |
| 0.1% | 32.1ms | 0.1% | 32.1ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:10` |
| 0.1% | 31.1ms | 0.1% | 32.2ms | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2016` |
| 0.1% | 30.6ms | 0.3% | 61.2ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1648` |
| 0.1% | 30.4ms | 0.1% | 30.4ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:560` |
| 0.1% | 30.3ms | 0.1% | 30.3ms | `statusEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.1% | 29.8ms | 0.2% | 40.6ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4350` |
| 0.1% | 29.3ms | 0.1% | 29.3ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1631` |
| 0.1% | 28.3ms | 0.1% | 28.3ms | `note` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowUpdates.ts:19` |
| 0.1% | 28.3ms | 0.1% | 28.3ms | `(anonymous)` | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/cjs/react-jsx-runtime.development.js` |
| 0.1% | 27.6ms | 0.1% | 27.6ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:42` |
| 0.1% | 27.0ms | 0.1% | 27.0ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:298` |
| 0.1% | 26.7ms | 0.1% | 26.7ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.1% | 26.2ms | 0.1% | 26.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:499` |
| 0.1% | 25.4ms | 0.1% | 25.4ms | `gridScale` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:119` |
| 0.1% | 24.8ms | 0.1% | 24.8ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:257` |
| 0.1% | 24.1ms | 0.1% | 24.1ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:499` |
| 0.1% | 24.1ms | 0.1% | 24.1ms | `isQuietThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/thoughts.ts:28` |
| 0.1% | 23.9ms | 0.1% | 23.9ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts` |
| 0.1% | 23.4ms | 0.2% | 37.7ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4312` |
| 0.1% | 22.9ms | 0.3% | 59.7ms | `findIndex` | `[native code]` |
| 0.1% | 22.6ms | 0.1% | 22.6ms | `stringify` | `[native code]` |
| 0.1% | 22.6ms | 0.1% | 22.6ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts` |
| 0.1% | 22.5ms | 0.1% | 24.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12008` |
| 0.1% | 22.3ms | 0.1% | 22.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11922` |
| 0.1% | 22.1ms | 0.1% | 22.1ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:311` |
| 0.1% | 22.0ms | 0.1% | 22.0ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:334` |
| 0.1% | 21.9ms | 0.1% | 21.9ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4324` |
| 0.1% | 21.9ms | 0.1% | 23.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9917` |
| 0.1% | 21.6ms | 0.2% | 40.3ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4413` |
| 0.1% | 21.3ms | 0.1% | 21.3ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/shared/rowMemo.ts:38` |
| 0.1% | 21.0ms | 0.1% | 21.0ms | `settingArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/hostSettings.ts:62` |
| 0.1% | 20.9ms | 0.1% | 20.9ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4408` |
| 0.1% | 20.9ms | 1.0% | 187.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:726` |
| 0.1% | 20.9ms | 0.1% | 22.8ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2360` |
| 0.1% | 20.7ms | 0.1% | 20.7ms | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:530` |
| 0.1% | 20.5ms | 0.1% | 24.1ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3957` |
| 0.1% | 20.4ms | 0.1% | 20.4ms | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:31` |
| 0.1% | 20.2ms | 0.1% | 20.2ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:139` |
| 0.1% | 20.0ms | 0.1% | 20.0ms | `sort` | `[native code]` |
| 0.1% | 19.5ms | 0.1% | 34.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4432` |
| 0.1% | 19.3ms | 0.1% | 22.6ms | `isWorkNarration` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5008` |
| 0.1% | 18.9ms | 0.1% | 18.9ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:177` |
| 0.1% | 18.9ms | 0.2% | 36.7ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1511` |
| 0.1% | 18.8ms | 0.9% | 175.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3652` |
| 0.1% | 18.8ms | 0.1% | 18.8ms | `cloneObject` | `[native code]` |
| 0.1% | 18.6ms | 0.1% | 18.6ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:517` |
| 0.1% | 18.5ms | 0.2% | 39.3ms | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1904` |
| 0.1% | 18.5ms | 0.1% | 24.3ms | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/scripts/measure/chat-sim-step-cost.ts:23` |
| 0.1% | 18.4ms | 0.1% | 33.4ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1460` |
| 0.1% | 18.4ms | 0.1% | 18.4ms | `seekReplay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.1% | 18.4ms | 0.1% | 18.4ms | `(unknown)` | `[native code]` |
| 0.1% | 18.4ms | 0.1% | 27.9ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4885` |
| 0.1% | 18.3ms | 0.2% | 36.5ms | `map` | `[native code]` |
| 0.1% | 18.0ms | 0.1% | 18.0ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:165` |
| 0.0% | 18.0ms | 0.0% | 18.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4315` |
| 0.0% | 17.7ms | 0.0% | 17.7ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9884` |
| 0.0% | 17.5ms | 0.9% | 175.2ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4403` |
| 0.0% | 17.5ms | 0.1% | 23.3ms | `shellCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:8` |
| 0.0% | 17.3ms | 0.0% | 17.3ms | `replyFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:316` |
| 0.0% | 17.2ms | 0.0% | 17.2ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts` |
| 0.0% | 17.0ms | 0.0% | 17.0ms | `push` | `[native code]` |
| 0.0% | 17.0ms | 0.0% | 17.0ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:176` |
| 0.0% | 16.9ms | 0.0% | 16.9ms | `runParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/runParts.ts:50` |
| 0.0% | 16.6ms | 0.1% | 27.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10783` |
| 0.0% | 16.4ms | 0.1% | 20.6ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11987` |
| 0.0% | 16.3ms | 0.0% | 16.3ms | `get` | `[native code]` |
| 0.0% | 16.2ms | 0.2% | 40.6ms | `steeredLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4056` |
| 0.0% | 16.1ms | 0.0% | 16.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:955` |
| 0.0% | 15.9ms | 0.0% | 15.9ms | `add` | `[native code]` |
| 0.0% | 15.8ms | 0.2% | 44.3ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3787` |
| 0.0% | 15.8ms | 0.4% | 83.0ms | `flatIntoArrayWithCallback` | `[native code]` |
| 0.0% | 15.5ms | 0.0% | 17.7ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:132` |
| 0.0% | 15.5ms | 0.1% | 18.6ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowChanges.ts:31` |
| 0.0% | 15.4ms | 0.0% | 15.4ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:363` |
| 0.0% | 15.3ms | 0.0% | 15.3ms | `putOrder` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:48` |
| 0.0% | 15.2ms | 0.6% | 109.3ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4323` |
| 0.0% | 15.1ms | 0.0% | 15.1ms | `headsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1935` |
| 0.0% | 15.0ms | 0.0% | 15.0ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:95` |
| 0.0% | 15.0ms | 0.7% | 133.4ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3972` |
| 0.0% | 14.8ms | 0.0% | 14.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12022` |
| 0.0% | 14.7ms | 0.1% | 18.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11938` |
| 0.0% | 14.6ms | 0.1% | 26.4ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2290` |
| 0.0% | 14.4ms | 0.0% | 14.4ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:48` |
| 0.0% | 14.3ms | 0.0% | 14.3ms | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:586` |
| 0.0% | 14.2ms | 0.0% | 14.2ms | `withTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts` |
| 0.0% | 14.1ms | 0.3% | 68.6ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:505` |
| 0.0% | 14.1ms | 0.0% | 14.1ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1645` |
| 0.0% | 13.9ms | 0.0% | 13.9ms | `statusEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2801` |
| 0.0% | 13.8ms | 0.0% | 13.8ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:414` |
| 0.0% | 13.7ms | 0.0% | 13.7ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4294` |
| 0.0% | 13.3ms | 0.0% | 17.8ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4435` |
| 0.0% | 13.1ms | 0.1% | 32.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4429` |
| 0.0% | 13.1ms | 0.0% | 13.1ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:343` |
| 0.0% | 13.0ms | 0.0% | 17.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12000` |
| 0.0% | 13.0ms | 0.0% | 13.0ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3352` |
| 0.0% | 12.7ms | 0.0% | 12.7ms | `get` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/shared/rowMemo.ts` |
| 0.0% | 12.6ms | 0.0% | 12.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10060` |
| 0.0% | 12.6ms | 0.0% | 12.6ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11957` |
| 0.0% | 12.6ms | 0.0% | 12.6ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:52` |
| 0.0% | 12.6ms | 0.1% | 27.6ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:774` |
| 0.0% | 12.5ms | 0.1% | 18.6ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12017` |
| 0.0% | 12.5ms | 0.1% | 19.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11955` |
| 0.0% | 12.4ms | 0.0% | 12.4ms | `liveGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:75` |
| 0.0% | 12.4ms | 10.0% | 1.81s | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1484` |
| 0.0% | 12.3ms | 0.0% | 12.3ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:191` |
| 0.0% | 12.3ms | 0.0% | 12.3ms | `emit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11619` |
| 0.0% | 12.2ms | 0.0% | 14.3ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:144` |
| 0.0% | 12.2ms | 0.0% | 12.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10984` |
| 0.0% | 12.1ms | 0.0% | 12.1ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1644` |
| 0.0% | 12.1ms | 0.1% | 28.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:948` |
| 0.0% | 12.0ms | 0.0% | 17.6ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11882` |
| 0.0% | 12.0ms | 0.0% | 12.0ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:300` |
| 0.0% | 11.9ms | 0.0% | 12.9ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:128` |
| 0.0% | 11.9ms | 0.0% | 11.9ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1166` |
| 0.0% | 11.8ms | 2.0% | 370.4ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3945` |
| 0.0% | 11.7ms | 16.3% | 2.94s | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4245` |
| 0.0% | 11.6ms | 0.3% | 68.7ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4209` |
| 0.0% | 11.5ms | 0.0% | 11.5ms | `WeakRef` | `[native code]` |
| 0.0% | 11.4ms | 0.0% | 11.4ms | `lineCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 11.4ms | 0.0% | 11.4ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:46` |
| 0.0% | 11.4ms | 0.0% | 11.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:770` |
| 0.0% | 11.3ms | 0.0% | 11.3ms | `includes` | `[native code]` |
| 0.0% | 11.3ms | 0.0% | 11.3ms | `publishRowSeq` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:104` |
| 0.0% | 11.2ms | 0.0% | 11.2ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:177` |
| 0.0% | 11.2ms | 0.0% | 13.8ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:187` |
| 0.0% | 11.1ms | 0.0% | 11.1ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:40` |
| 0.0% | 11.1ms | 0.0% | 15.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11991` |
| 0.0% | 11.1ms | 0.0% | 12.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11953` |
| 0.0% | 11.0ms | 0.0% | 11.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10866` |
| 0.0% | 10.9ms | 0.0% | 10.9ms | `pullRequestRowKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 10.9ms | 0.0% | 10.9ms | `rowAirLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:37` |
| 0.0% | 10.8ms | 0.0% | 10.8ms | `LINE` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 10.8ms | 0.0% | 11.7ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:184` |
| 0.0% | 10.7ms | 0.0% | 10.7ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4567` |
| 0.0% | 10.7ms | 0.0% | 11.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12031` |
| 0.0% | 10.4ms | 0.0% | 11.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11961` |
| 0.0% | 10.4ms | 0.0% | 10.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11928` |
| 0.0% | 10.4ms | 0.0% | 10.4ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10993` |
| 0.0% | 10.3ms | 0.0% | 11.5ms | `noteNotRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:129` |
| 0.0% | 10.3ms | 0.0% | 12.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12005` |
| 0.0% | 10.2ms | 0.0% | 14.7ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4569` |
| 0.0% | 10.2ms | 0.1% | 24.6ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4877` |
| 0.0% | 10.2ms | 0.0% | 11.3ms | `startsSession` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1415` |
| 0.0% | 10.1ms | 0.0% | 10.1ms | `liveWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 10.1ms | 0.0% | 10.1ms | `Symbol` | `[native code]` |
| 0.0% | 10.1ms | 0.4% | 82.1ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:331` |
| 0.0% | 10.0ms | 0.0% | 10.0ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:85` |
| 0.0% | 10.0ms | 0.0% | 10.0ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 9.9ms | 0.1% | 29.7ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4210` |
| 0.0% | 9.9ms | 0.0% | 11.0ms | `markAgentProgressSource` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:106` |
| 0.0% | 9.8ms | 0.2% | 41.1ms | `every` | `[native code]` |
| 0.0% | 9.7ms | 0.3% | 65.4ms | `flatMap` | `[native code]` |
| 0.0% | 9.7ms | 0.0% | 9.7ms | `lateSteersLast` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 9.7ms | 0.0% | 9.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11976` |
| 0.0% | 9.7ms | 0.0% | 9.7ms | `storedOverrides` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:76` |
| 0.0% | 9.5ms | 0.0% | 9.5ms | `latestRunSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 9.4ms | 0.0% | 11.4ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:506` |
| 0.0% | 9.3ms | 1.4% | 258.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9965` |
| 0.0% | 9.2ms | 0.0% | 9.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9919` |
| 0.0% | 9.2ms | 0.1% | 27.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:801` |
| 0.0% | 9.1ms | 0.0% | 9.1ms | `unwrap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:231` |
| 0.0% | 9.1ms | 13.4% | 2.41s | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:842` |
| 0.0% | 9.1ms | 0.0% | 9.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:609` |
| 0.0% | 9.1ms | 0.0% | 9.1ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:562` |
| 0.0% | 9.1ms | 0.0% | 9.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11021` |
| 0.0% | 9.0ms | 0.0% | 11.1ms | `chunked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:44` |
| 0.0% | 8.9ms | 0.0% | 8.9ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:201` |
| 0.0% | 8.9ms | 0.0% | 11.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11897` |
| 0.0% | 8.9ms | 0.0% | 16.6ms | `drawsNothing` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2871` |
| 0.0% | 8.9ms | 0.0% | 13.3ms | `hasMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:6` |
| 0.0% | 8.8ms | 0.0% | 9.9ms | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4996` |
| 0.0% | 8.8ms | 0.0% | 13.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11932` |
| 0.0% | 8.6ms | 0.1% | 20.7ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:518` |
| 0.0% | 8.6ms | 0.0% | 8.6ms | `isSubagentGroup` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentRows.ts:107` |
| 0.0% | 8.6ms | 0.0% | 8.6ms | `sameIds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:483` |
| 0.0% | 8.5ms | 0.0% | 11.8ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:201` |
| 0.0% | 8.5ms | 0.1% | 32.1ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4572` |
| 0.0% | 8.5ms | 0.0% | 8.5ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:510` |
| 0.0% | 8.3ms | 0.0% | 8.3ms | `isLiveLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1881` |
| 0.0% | 8.3ms | 0.0% | 8.3ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 8.3ms | 0.3% | 55.5ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2295` |
| 0.0% | 8.3ms | 0.0% | 8.3ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 8.3ms | 0.0% | 8.3ms | `chatThread` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:8791` |
| 0.0% | 8.2ms | 0.0% | 8.2ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowChanges.ts:30` |
| 0.0% | 8.2ms | 0.0% | 8.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:634` |
| 0.0% | 8.1ms | 0.0% | 15.8ms | `appendThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:317` |
| 0.0% | 8.0ms | 0.0% | 8.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2270` |
| 0.0% | 8.0ms | 0.0% | 8.0ms | `turnTotals` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11284` |
| 0.0% | 7.9ms | 0.0% | 7.9ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1544` |
| 0.0% | 7.9ms | 0.0% | 7.9ms | `MessagePlacement` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts` |
| 0.0% | 7.9ms | 0.0% | 7.9ms | `chunked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:47` |
| 0.0% | 7.9ms | 0.0% | 9.9ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4203` |
| 0.0% | 7.9ms | 0.0% | 7.9ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:426` |
| 0.0% | 7.9ms | 0.1% | 25.6ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:503` |
| 0.0% | 7.8ms | 0.0% | 7.8ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 7.8ms | 0.1% | 30.1ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:96` |
| 0.0% | 7.8ms | 0.8% | 158.0ms | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1902` |
| 0.0% | 7.8ms | 0.0% | 7.8ms | `landSteer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11434` |
| 0.0% | 7.7ms | 0.8% | 148.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:725` |
| 0.0% | 7.6ms | 0.0% | 7.6ms | `publish` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowUpdates.ts:22` |
| 0.0% | 7.6ms | 0.0% | 7.6ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11699` |
| 0.0% | 7.6ms | 0.0% | 11.8ms | `withoutDrafts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3580` |
| 0.0% | 7.6ms | 0.0% | 7.6ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11971` |
| 0.0% | 7.6ms | 0.0% | 7.6ms | `isAgentPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2158` |
| 0.0% | 7.6ms | 0.0% | 7.6ms | `turnHeaderId` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4170` |
| 0.0% | 7.6ms | 0.0% | 7.6ms | `max` | `[native code]` |
| 0.0% | 7.6ms | 0.0% | 9.8ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:514` |
| 0.0% | 7.6ms | 0.0% | 7.6ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4404` |
| 0.0% | 7.5ms | 0.0% | 7.5ms | `latestRunSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4906` |
| 0.0% | 7.5ms | 0.0% | 8.7ms | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:140` |
| 0.0% | 7.5ms | 0.0% | 12.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4434` |
| 0.0% | 7.5ms | 0.0% | 7.5ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:120` |
| 0.0% | 7.4ms | 0.0% | 7.4ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4423` |
| 0.0% | 7.4ms | 0.0% | 8.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11975` |
| 0.0% | 7.4ms | 0.0% | 7.4ms | `isIncomingRunLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2867` |
| 0.0% | 7.2ms | 0.0% | 7.2ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 7.2ms | 0.0% | 7.2ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:45` |
| 0.0% | 7.2ms | 0.0% | 7.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4328` |
| 0.0% | 7.1ms | 0.0% | 7.1ms | `markPullRequestActivityVersion` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:434` |
| 0.0% | 7.1ms | 0.0% | 8.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10989` |
| 0.0% | 7.0ms | 0.0% | 10.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12013` |
| 0.0% | 7.0ms | 0.0% | 7.0ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1404` |
| 0.0% | 7.0ms | 0.0% | 7.0ms | `lastWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:147` |
| 0.0% | 7.0ms | 0.0% | 7.0ms | `hiddenInBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 7.0ms | 0.0% | 7.0ms | `Map` | `[native code]` |
| 0.0% | 7.0ms | 0.0% | 16.2ms | `continuationStart` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4243` |
| 0.0% | 7.0ms | 0.0% | 7.0ms | `markPullRequestCommandVersion` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:437` |
| 0.0% | 6.9ms | 0.0% | 11.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4172` |
| 0.0% | 6.9ms | 0.0% | 8.9ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:211` |
| 0.0% | 6.9ms | 0.0% | 6.9ms | `stopSeesTurnOpen` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9370` |
| 0.0% | 6.9ms | 0.0% | 6.9ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:115` |
| 0.0% | 6.8ms | 0.0% | 6.8ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:349` |
| 0.0% | 6.8ms | 0.0% | 6.8ms | `finish` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:45` |
| 0.0% | 6.8ms | 0.0% | 6.8ms | `/(?<![\w/.:#-])([\w-][\w.-]*)\/([\w.-]+)#(\d+)\b/g` | `[native code]` |
| 0.0% | 6.8ms | 0.0% | 9.3ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:517` |
| 0.0% | 6.8ms | 0.0% | 6.8ms | `delete` | `[native code]` |
| 0.0% | 6.7ms | 0.1% | 21.3ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:167` |
| 0.0% | 6.7ms | 0.0% | 6.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:21` |
| 0.0% | 6.7ms | 0.0% | 6.7ms | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:129` |
| 0.0% | 6.7ms | 0.0% | 6.7ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:292` |
| 0.0% | 6.7ms | 9.2% | 1.66s | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9893` |
| 0.0% | 6.7ms | 0.0% | 6.7ms | `namedIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:879` |
| 0.0% | 6.7ms | 0.0% | 6.7ms | `drawnTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3650` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2925` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `fromEntries` | `[native code]` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `rowMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:242` |
| 0.0% | 6.6ms | 0.1% | 28.6ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4583` |
| 0.0% | 6.5ms | 0.0% | 14.4ms | `isReply` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1870` |
| 0.0% | 6.5ms | 0.5% | 100.4ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1608` |
| 0.0% | 6.5ms | 0.0% | 6.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:601` |
| 0.0% | 6.5ms | 0.0% | 6.5ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:56` |
| 0.0% | 6.5ms | 0.1% | 29.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:986` |
| 0.0% | 6.5ms | 0.0% | 6.5ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 6.4ms | 0.0% | 6.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11023` |
| 0.0% | 6.4ms | 1.3% | 235.3ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4307` |
| 0.0% | 6.4ms | 0.0% | 8.9ms | `withRetry` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3716` |
| 0.0% | 6.4ms | 0.0% | 6.4ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1647` |
| 0.0% | 6.4ms | 0.0% | 6.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11934` |
| 0.0% | 6.4ms | 0.0% | 6.4ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:289` |
| 0.0% | 6.3ms | 0.2% | 44.6ms | `hidesEveryCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:30` |
| 0.0% | 6.3ms | 0.0% | 6.3ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:267` |
| 0.0% | 6.3ms | 0.0% | 6.3ms | `isWorkNarration` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5006` |
| 0.0% | 6.3ms | 1.5% | 278.0ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:301` |
| 0.0% | 6.2ms | 0.0% | 6.2ms | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:115` |
| 0.0% | 6.2ms | 0.5% | 107.8ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:676` |
| 0.0% | 6.2ms | 0.0% | 6.2ms | `matchAll` | `[native code]` |
| 0.0% | 6.2ms | 0.0% | 8.3ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11706` |
| 0.0% | 6.1ms | 0.0% | 8.1ms | `takeChangedProgress` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:91` |
| 0.0% | 6.1ms | 0.0% | 9.6ms | `update` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:37` |
| 0.0% | 6.1ms | 0.0% | 8.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12014` |
| 0.0% | 6.0ms | 0.0% | 7.2ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:148` |
| 0.0% | 5.9ms | 0.0% | 8.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:689` |
| 0.0% | 5.9ms | 0.0% | 5.9ms | `views` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:917` |
| 0.0% | 5.9ms | 0.1% | 32.8ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:703` |
| 0.0% | 5.8ms | 0.0% | 5.8ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2291` |
| 0.0% | 5.8ms | 0.0% | 10.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9926` |
| 0.0% | 5.8ms | 0.0% | 5.8ms | `/&&\|\\|\\|\|\$\(\|[;\n&\|()]\|(?:(?:\\[^\s]\|(?!\$\()[^\s;&\|()]))+/g` | `[native code]` |
| 0.0% | 5.8ms | 1.6% | 288.7ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4081` |
| 0.0% | 5.7ms | 0.0% | 5.7ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:255` |
| 0.0% | 5.7ms | 0.0% | 5.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:505` |
| 0.0% | 5.7ms | 0.0% | 5.7ms | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:332` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `now` | `[native code]` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11022` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `hiddenInBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts:202` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12002` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:27` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3480` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `chatThread` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1619` |
| 0.0% | 5.6ms | 0.2% | 48.9ms | `joins` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:265` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `clearTimeout` | `[native code]` |
| 0.0% | 5.5ms | 0.0% | 7.9ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2867` |
| 0.0% | 5.5ms | 0.0% | 6.5ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2546` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `views` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:975` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `isEditTool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:358` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:360` |
| 0.0% | 5.5ms | 0.0% | 14.1ms | `foldsInOrder` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5197` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `opensBackgroundTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2003` |
| 0.0% | 5.4ms | 0.1% | 18.2ms | `noticeUnderFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1956` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3360` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:466` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `liveLineFrame` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:123` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1516` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4430` |
| 0.0% | 5.3ms | 0.0% | 13.3ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:320` |
| 0.0% | 5.3ms | 0.0% | 8.8ms | `readCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/renderCall.ts:52` |
| 0.0% | 5.2ms | 0.0% | 5.2ms | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 5.2ms | 0.0% | 6.1ms | `isWorkNarration` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5007` |
| 0.0% | 5.2ms | 0.0% | 14.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11985` |
| 0.0% | 5.1ms | 0.0% | 5.1ms | `shapedLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3641` |
| 0.0% | 5.1ms | 0.0% | 5.1ms | `earlierRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 5.1ms | 0.0% | 5.1ms | `bareWorked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 5.0ms | 0.0% | 5.0ms | `keys` | `[native code]` |
| 0.0% | 5.0ms | 0.0% | 5.0ms | `shellCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:9` |
| 0.0% | 5.0ms | 0.0% | 5.0ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:299` |
| 0.0% | 5.0ms | 0.0% | 5.0ms | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:116` |
| 0.0% | 5.0ms | 0.0% | 5.0ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:348` |
| 0.0% | 4.8ms | 0.0% | 4.8ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:519` |
| 0.0% | 4.8ms | 0.2% | 43.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2359` |
| 0.0% | 4.7ms | 0.0% | 4.7ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1105` |
| 0.0% | 4.7ms | 0.0% | 4.7ms | `keepsReplyRoom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2738` |
| 0.0% | 4.7ms | 0.0% | 8.9ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11964` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2879` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowChanges.ts:32` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts` |
| 0.0% | 4.6ms | 13.5% | 2.44s | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11905` |
| 0.0% | 4.6ms | 0.0% | 5.8ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10682` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `headsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1938` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `markTranscriptSummaryVersion` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:440` |
| 0.0% | 4.6ms | 0.0% | 5.5ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10776` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts` |
| 0.0% | 4.6ms | 0.0% | 12.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2309` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:196` |
| 0.0% | 4.5ms | 0.0% | 17.6ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1457` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `cachedToolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `cachedToolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:359` |
| 0.0% | 4.5ms | 0.0% | 15.0ms | `out` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2565` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 4.5ms | 0.0% | 9.8ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:948` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `base` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:133` |
| 0.0% | 4.5ms | 1.2% | 217.0ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:386` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:112` |
| 0.0% | 4.4ms | 0.1% | 19.9ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12012` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `views` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:916` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:425` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `startedTasks` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/taskLines.ts:18` |
| 0.0% | 4.4ms | 0.0% | 8.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11950` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `wokenUnderFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1963` |
| 0.0% | 4.4ms | 0.0% | 5.4ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:518` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `visibleToolItems` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:23` |
| 0.0% | 4.4ms | 0.1% | 33.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2792` |
| 0.0% | 4.4ms | 0.0% | 8.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12007` |
| 0.0% | 4.3ms | 0.8% | 155.8ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1564` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `rowMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:288` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4927` |
| 0.0% | 4.3ms | 0.0% | 5.5ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:387` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:142` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `get` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/shared/rowMemo.ts:28` |
| 0.0% | 4.3ms | 0.0% | 5.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2606` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `noticeOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:66` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:243` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `clear` | `[native code]` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:603` |
| 0.0% | 4.3ms | 0.0% | 7.9ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11956` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `tailGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `serialOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowChanges.ts:17` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `isRetryablePrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 4.3ms | 0.0% | 6.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11966` |
| 0.0% | 4.2ms | 1.3% | 245.4ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4085` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `staysOut` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3440` |
| 0.0% | 4.2ms | 0.0% | 12.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:869` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10350` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `/(?:edit\|write\|patch\|replace\|notebookedit)/` | `[native code]` |
| 0.0% | 4.2ms | 0.0% | 5.4ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:132` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `toolDiffs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2543` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:128` |
| 0.0% | 4.1ms | 0.3% | 61.9ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2590` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1461` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/runningTray.ts` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts` |
| 0.0% | 4.1ms | 0.0% | 7.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5018` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `turnTotals` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11262` |
| 0.0% | 4.1ms | 0.0% | 11.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:867` |
| 0.0% | 4.1ms | 0.0% | 5.1ms | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:127` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `foldSegments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1947` |
| 0.0% | 4.0ms | 0.0% | 5.1ms | `withTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:66` |
| 0.0% | 4.0ms | 0.0% | 4.0ms | `staysOut` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 4.0ms | 0.0% | 4.0ms | `keptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 0.0% | 4.0ms | 0.0% | 4.0ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:208` |
| 0.0% | 3.8ms | 0.0% | 3.8ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:305` |
| 0.0% | 3.7ms | 0.0% | 3.7ms | `noteChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:465` |
| 0.0% | 3.7ms | 0.0% | 13.5ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:132` |
| 0.0% | 3.7ms | 0.0% | 3.7ms | `holdEdit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 3.7ms | 0.0% | 4.9ms | `test` | `[native code]` |
| 0.0% | 3.7ms | 0.0% | 3.7ms | `endAssistantSegment` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 3.7ms | 0.0% | 3.7ms | `headsOwnTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 3.7ms | 0.0% | 3.7ms | `isWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts` |
| 0.0% | 3.7ms | 0.0% | 3.7ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:267` |
| 0.0% | 3.7ms | 0.0% | 4.9ms | `exec` | `[native code]` |
| 0.0% | 3.7ms | 0.0% | 3.7ms | `backgroundEnds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4990` |
| 0.0% | 3.6ms | 0.0% | 5.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11998` |
| 0.0% | 3.6ms | 0.0% | 6.5ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2935` |
| 0.0% | 3.6ms | 0.0% | 6.1ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:207` |
| 0.0% | 3.6ms | 0.0% | 6.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11999` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `ownsSlot` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:384` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10969` |
| 0.0% | 3.6ms | 1.4% | 264.6ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:650` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10958` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1398` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10890` |
| 0.0% | 3.5ms | 0.0% | 12.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11951` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts` |
| 0.0% | 3.5ms | 0.0% | 7.6ms | `unsentTaken` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:13269` |
| 0.0% | 3.5ms | 0.0% | 4.6ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3641` |
| 0.0% | 3.5ms | 0.0% | 5.9ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2549` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4938` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1011` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:428` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11733` |
| 0.0% | 3.5ms | 0.0% | 9.1ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:502` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `/(?:^\|[_./:\s])(?:html_)?render(?:\s*\([^)]*\))?$/i` | `[native code]` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10943` |
| 0.0% | 3.4ms | 0.0% | 11.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10879` |
| 0.0% | 3.4ms | 0.0% | 6.7ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3016` |
| 0.0% | 3.4ms | 0.0% | 9.1ms | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:846` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `compactPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4454` |
| 0.0% | 3.4ms | 0.0% | 5.6ms | `keepsOwnRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4648` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `firstDateUnchanged` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | ````/\?\|```\|~~~\|\n\s*\n\|^\s*(?:[-*+]\|\d+[.)])\s\|\]\(\|https?:\/\//m```` | `[native code]` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `spanTimes` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:84` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1389` |
| 0.0% | 3.4ms | 0.3% | 69.4ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:258` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `unwrap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:157` |
| 0.0% | 3.4ms | 0.1% | 21.4ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3917` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3012` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2992` |
| 0.0% | 3.3ms | 0.0% | 5.5ms | `ownSteerIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4015` |
| 0.0% | 3.3ms | 0.0% | 4.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:963` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `shellCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:7` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `/(^\|[ \t;&\|])#.*$/gm` | `[native code]` |
| 0.0% | 3.3ms | 0.0% | 4.6ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:319` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `commandSaid` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/commandActions.ts:1283` |
| 0.0% | 3.3ms | 0.0% | 4.4ms | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:42` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4548` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `harnessIntoStretches` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2185` |
| 0.0% | 3.3ms | 0.5% | 92.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:769` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:508` |
| 0.0% | 3.3ms | 0.0% | 9.7ms | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4624` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `turnChangedFiles` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:366` |
| 0.0% | 3.3ms | 97.5% | 17.56s | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/scripts/measure/chat-sim-step-cost.ts:22` |
| 0.0% | 3.3ms | 0.9% | 168.6ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:724` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `/[.!?](?:\s+\|$)/` | `[native code]` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:831` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:393` |
| 0.0% | 3.3ms | 48.5% | 8.73s | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:331` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3908` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 3.2ms | 0.0% | 4.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10836` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4935` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10694` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10891` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `steeredAsk` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2039` |
| 0.0% | 3.2ms | 0.0% | 4.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2577` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2282` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `turnFoldStyle` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts` |
| 0.0% | 3.2ms | 0.5% | 102.9ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:375` |
| 0.0% | 3.2ms | 0.0% | 5.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:871` |
| 0.0% | 3.2ms | 0.0% | 5.6ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2724` |
| 0.0% | 3.2ms | 0.0% | 4.3ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:309` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3991` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `noteChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:469` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `repliesIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2067` |
| 0.0% | 3.2ms | 0.8% | 160.7ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:332` |
| 0.0% | 3.2ms | 0.0% | 6.9ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:149` |
| 0.0% | 3.2ms | 0.2% | 37.2ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3935` |
| 0.0% | 3.2ms | 0.0% | 6.5ms | `wallSpan` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:166` |
| 0.0% | 3.2ms | 0.0% | 15.0ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:98` |
| 0.0% | 3.1ms | 0.0% | 5.4ms | `foldBackgroundTurns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts:180` |
| 0.0% | 3.1ms | 0.0% | 7.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12016` |
| 0.0% | 3.1ms | 0.0% | 11.7ms | `prevDrawnRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2889` |
| 0.0% | 3.1ms | 0.0% | 5.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10874` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `translatorFor` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/i18n.ts:165` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:559` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `textFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2494` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3788` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11154` |
| 0.0% | 3.1ms | 0.0% | 17.1ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4570` |
| 0.0% | 3.1ms | 0.0% | 9.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:877` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `rowGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:288` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `cliHost` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:295` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:999` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `githubConnectNeed` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/githubConnect.ts:184` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10974` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `/^(?:(?:let me\|i['\u2019]ll\|i will) (?:check\|read\|look\|inspect\|search\|run\|test\|review\|verify\|wait)\|(?:i['\u2019]m \|i am )?(?:checking\|reading\|looking\|inspecting\|searching\|running\|testing\|reviewing\|verifying\|waiting))\b/i` | `[native code]` |
| 0.0% | 3.0ms | 0.0% | 4.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10944` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `turnStopCause` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `lastWalkthrough` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/walkthroughModel.ts:156` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `harnessIntoStretches` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4414` |
| 0.0% | 2.9ms | 0.0% | 4.1ms | `split` | `[native code]` |
| 0.0% | 2.9ms | 0.0% | 2.9ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1610` |
| 0.0% | 2.9ms | 0.0% | 6.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12030` |
| 0.0% | 2.9ms | 0.0% | 2.9ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:177` |
| 0.0% | 2.8ms | 0.0% | 2.8ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1144` |
| 0.0% | 2.8ms | 0.0% | 2.8ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:504` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `deref` | `[native code]` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `drawsNothing` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:30` |
| 0.0% | 2.5ms | 0.0% | 10.2ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:208` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `runningCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4361` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:953` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3900` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:365` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `has` | `[native code]` |
| 0.0% | 2.4ms | 1.2% | 216.1ms | `nextSeq` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:944` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2419` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 2.4ms | 0.0% | 4.5ms | `gridLength` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:5` |
| 0.0% | 2.4ms | 5.1% | 919.4ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4075` |
| 0.0% | 2.4ms | 0.1% | 24.2ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3968` |
| 0.0% | 2.4ms | 0.0% | 13.3ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4578` |
| 0.0% | 2.4ms | 0.1% | 21.5ms | `runIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:127` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11766` |
| 0.0% | 2.4ms | 0.1% | 23.4ms | `endAssistantSegment` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11609` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `keepsOwnRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.4ms | 0.0% | 11.6ms | `mcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:43` |
| 0.0% | 2.3ms | 0.0% | 4.6ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:322` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10434` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:621` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `steerDialogueIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5063` |
| 0.0% | 2.3ms | 9.3% | 1.69s | `seekReplay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:2242` |
| 0.0% | 2.3ms | 0.0% | 8.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2613` |
| 0.0% | 2.3ms | 0.0% | 5.5ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10347` |
| 0.0% | 2.3ms | 0.0% | 4.6ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11151` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `toolEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:505` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `clearPlanScope` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/planScopeDriftStore.ts:75` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1403` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `openFolds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.3ms | 0.1% | 20.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11029` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `workedHeadGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:261` |
| 0.0% | 2.3ms | 0.0% | 4.3ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4346` |
| 0.0% | 2.3ms | 0.2% | 52.4ms | `shapeAs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3942` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:205` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `mergeThoughts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/thoughts.ts:39` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `editsCard` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3382` |
| 0.0% | 2.3ms | 0.1% | 20.2ms | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:850` |
| 0.0% | 2.2ms | 0.0% | 3.2ms | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/scripts/measure/chat-sim-step-cost.ts:21` |
| 0.0% | 2.2ms | 1.5% | 285.5ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4086` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `citeBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9479` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `renderedBody` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` |
| 0.0% | 2.2ms | 0.0% | 8.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11979` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `idleCompactingLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `endedTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `recordedPromptParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/inlinePrompt.ts:181` |
| 0.0% | 2.2ms | 0.0% | 3.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:954` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 2.2ms | 0.0% | 16.3ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:145` |
| 0.0% | 2.2ms | 3.7% | 674.5ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3799` |
| 0.0% | 2.2ms | 0.0% | 6.3ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:301` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:936` |
| 0.0% | 2.2ms | 0.0% | 5.9ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11993` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `hatSaysEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:144` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:982` |
| 0.0% | 2.2ms | 0.0% | 7.8ms | `appendLaneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:596` |
| 0.0% | 2.2ms | 0.2% | 37.5ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:202` |
| 0.0% | 2.2ms | 0.6% | 121.8ms | `pullRequestSourceCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:136` |
| 0.0% | 2.2ms | 0.0% | 3.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11960` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3443` |
| 0.0% | 2.2ms | 0.0% | 12.4ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4242` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:507` |
| 0.0% | 2.2ms | 0.2% | 43.2ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4876` |
| 0.0% | 2.2ms | 0.0% | 17.8ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:169` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `isBeforeFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2741` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `ownerRecord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:318` |
| 0.0% | 2.2ms | 0.0% | 13.1ms | `transcriptLineRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:45` |
| 0.0% | 2.2ms | 0.0% | 7.7ms | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1903` |
| 0.0% | 2.2ms | 0.2% | 51.8ms | `foldSegments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1966` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `observeWorking` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10982` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4632` |
| 0.0% | 2.2ms | 0.0% | 6.8ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:199` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `carryPrompts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11388` |
| 0.0% | 2.2ms | 0.1% | 25.1ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:499` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `MessagePlacement` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:18` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `RowSeq` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:31` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `performIteration` | `[native code]` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:376` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `imagesFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:299` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `stopSeesTurnOpen` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:446` |
| 0.0% | 2.1ms | 0.0% | 16.9ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3796` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `earlierRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4848` |
| 0.0% | 2.1ms | 0.0% | 10.8ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:504` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `promptAuthor` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/multiplayer/participants.ts` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:97` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4206` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `afterSends` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4495` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `cutLongRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/runParts.ts` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `lateSteersLast` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1823` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12035` |
| 0.0% | 2.1ms | 0.0% | 8.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10739` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 2.1ms | 0.1% | 35.1ms | `parseJSON` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:584` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `staysOut` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3403` |
| 0.0% | 2.1ms | 0.0% | 4.4ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4319` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `dropOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:605` |
| 0.0% | 2.1ms | 0.0% | 3.3ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:909` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `stringValue` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:6` |
| 0.0% | 2.1ms | 0.0% | 9.9ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:303` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `isAnswer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1781` |
| 0.0% | 2.1ms | 2.8% | 517.7ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:723` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `foldedBackgroundIds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10992` |
| 0.0% | 2.1ms | 0.0% | 7.8ms | `withoutWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:171` |
| 0.0% | 2.1ms | 0.5% | 90.6ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:919` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `isTodoToolCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/hiddenTools.ts` |
| 0.0% | 2.1ms | 0.0% | 3.4ms | `stopRunning` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:827` |
| 0.0% | 2.1ms | 0.0% | 3.4ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4206` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `foldTailTurns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3042` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.1ms | 0.0% | 6.3ms | `shownAgentNames` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1997` |
| 0.0% | 2.1ms | 0.0% | 5.5ms | `incomingPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:352` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `noteReplace` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 2.1ms | 0.1% | 30.7ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:974` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `storedOverrides` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `settleCompactions` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 2.0ms | 0.1% | 24.3ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1453` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:353` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `readMember` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:71` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:192` |
| 0.0% | 2.0ms | 0.0% | 3.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2887` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `sessionEntryList` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `/(?<=\s)/` | `[native code]` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `splice` | `[native code]` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `autoResumeAttempt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/autoResumeStatus.ts:15` |
| 0.0% | 2.0ms | 0.3% | 60.0ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:207` |
| 0.0% | 2.0ms | 0.0% | 6.2ms | `textFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:288` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `isCompletedPlumbingTool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/hiddenTools.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `shellCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 2.0ms | 0.5% | 91.0ms | `nextSeq` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:945` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2714` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:952` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10945` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12038` |
| 0.0% | 2.0ms | 0.0% | 4.2ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:204` |
| 0.0% | 2.0ms | 0.0% | 5.8ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10995` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `isAnswer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.0ms | 0.1% | 27.8ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2574` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `textFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:284` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:332` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `isEditCard` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2770` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `reduceAgentPair` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentPairs.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10447` |
| 0.0% | 2.0ms | 0.0% | 14.2ms | `steps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4908` |
| 0.0% | 2.0ms | 0.2% | 39.8ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:513` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `isLiveStep` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 2.0ms | 0.0% | 3.2ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowChanges.ts:29` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `withoutAssignments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:139` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11162` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `promptRecorded` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/handedBack.ts:28` |
| 0.0% | 1.9ms | 0.0% | 3.1ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11748` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `(anonymous)` | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/cjs/react.development.js:1000` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `readMember` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `translatorFor` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/i18n.ts` |
| 0.0% | 1.9ms | 0.0% | 9.4ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4218` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `foldedWithoutWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11035` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2522` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1609` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:551` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `step` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/permissions/cardHeight.ts` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `mix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3340` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `imagesFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:298` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1463` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `rowMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:239` |
| 0.0% | 1.8ms | 0.4% | 78.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2435` |
| 0.0% | 1.8ms | 0.0% | 1.8ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:181` |
| 0.0% | 1.8ms | 0.0% | 4.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2929` |
| 0.0% | 1.8ms | 0.0% | 1.8ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3978` |
| 0.0% | 1.7ms | 0.0% | 1.7ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:259` |
| 0.0% | 1.7ms | 0.0% | 1.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11994` |
| 0.0% | 1.6ms | 0.0% | 1.6ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:264` |
| 0.0% | 1.5ms | 0.0% | 1.5ms | `awaitsPermission` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/toolGroups.ts` |
| 0.0% | 1.4ms | 0.0% | 1.4ms | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:525` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `namedIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `sentByPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:518` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:333` |
| 0.0% | 1.3ms | 0.0% | 2.4ms | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:102` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `incomingContext` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.3ms | 0.0% | 2.3ms | `noteNotRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:127` |
| 0.0% | 1.2ms | 0.2% | 52.3ms | `startedTasks` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/taskLines.ts:22` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5009` |
| 0.0% | 1.2ms | 0.1% | 29.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:768` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:133` |
| 0.0% | 1.2ms | 0.0% | 2.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2830` |
| 0.0% | 1.2ms | 0.0% | 9.9ms | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:849` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `closeBatch` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11871` |
| 0.0% | 1.2ms | 0.2% | 41.9ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10884` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `values` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isBeforeFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2740` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4972` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `/^\d+$/` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 5.5ms | `retryTargetAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:351` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `lastWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:149` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:171` |
| 0.0% | 1.2ms | 0.0% | 11.6ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9887` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `publishedSubagentViews` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:15991` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4246` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isReply` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `offerResult` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:59` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `/^[A-Za-z_]\w*=/` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1620` |
| 0.0% | 1.2ms | 0.6% | 118.7ms | `runIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:126` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `endsTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:877` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `harnessIntoStretches` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2187` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `footerEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2960` |
| 0.0% | 1.2ms | 0.0% | 7.7ms | `isReceivedLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2148` |
| 0.0% | 1.2ms | 0.0% | 2.1ms | `lastWalkthrough` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/walkthroughModel.ts:159` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `sessionUpdate` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/records.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:139` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `subsessionCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/subsessionCalls.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2989` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `endsDrawingRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 1.2ms | 0.0% | 2.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2610` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3350` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `openBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:270` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `lastWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:152` |
| 0.0% | 1.2ms | 0.0% | 3.5ms | `imagesFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:307` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `agentKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/shared/agentKey.ts` |
| 0.0% | 1.2ms | 0.0% | 3.4ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1496` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isLiveThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowChanges.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4873` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `carryOpenCalls` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9576` |
| 0.0% | 1.2ms | 0.0% | 8.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4438` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:281` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `out` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `get` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/shared/rowMemo.ts:25` |
| 0.0% | 1.2ms | 0.0% | 15.4ms | `shownQueue` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:13930` |
| 0.0% | 1.2ms | 0.2% | 40.7ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:202` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10576` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `publishedSubagentViews` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `inOrder` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 1.2ms | 0.0% | 11.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11925` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:560` |
| 0.0% | 1.2ms | 0.0% | 5.7ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10700` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `fromAgent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:327` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `/(?:^\|\s)\u00B7\s*turn\s+\d+\s*,\s*[\w -]+(?::[^\n]*)?$/i` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `settingArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/hostSettings.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `visit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `appendThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:41` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 1.2ms | 0.1% | 19.5ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1406` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:99` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `keptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:87` |
| 0.0% | 1.2ms | 0.0% | 17.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2781` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1969` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3937` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3716` |
| 0.0% | 1.2ms | 0.0% | 3.5ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:615` |
| 0.0% | 1.2ms | 0.0% | 2.5ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11768` |
| 0.0% | 1.2ms | 0.2% | 53.9ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1505` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:152` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:448` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` |
| 0.0% | 1.2ms | 0.0% | 4.7ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10492` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `prompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:148` |
| 0.0% | 1.2ms | 0.0% | 9.0ms | `appendThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:318` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:701` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4211` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4571` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `/^\[([^\]\n]{1,64})\]\s+(\S[\s\S]*)$/` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `tailMidTurnShown` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:8710` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `earlierRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4829` |
| 0.0% | 1.2ms | 0.1% | 20.6ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4322` |
| 0.0% | 1.2ms | 0.0% | 2.1ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11718` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `withTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:67` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4371` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `resultTokenSplit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/tokenSplit.ts:83` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `backgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11182` |
| 0.0% | 1.2ms | 0.0% | 2.3ms | `next` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2666` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isRetryContinuation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/retryState.ts:189` |
| 0.0% | 1.1ms | 1.4% | 259.8ms | `pullRequestRowKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:452` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:5` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11170` |
| 0.0% | 1.1ms | 0.5% | 96.1ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4083` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `settingsAskCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/githubConnect.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3336` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `/^[A-Za-z_]\w*=$/` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `personCameIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3458` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `cachedToolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:356` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `/~resume-\d+$/` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 3.5ms | `githubConnectNeed` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/githubConnect.ts:186` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `namedIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:870` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `replyFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 1.1ms | 0.1% | 20.6ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2440` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `liveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3602` |
| 0.0% | 1.1ms | 0.0% | 17.5ms | `incomingPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:366` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `withSender` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:389` |
| 0.0% | 1.1ms | 0.1% | 25.6ms | `repliesIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2066` |
| 0.0% | 1.1ms | 0.0% | 2.1ms | `reduceLiveState` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9341` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10491` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:254` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:9` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `think` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 5.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2694` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `githubConnectCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/githubConnect.ts:149` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1115` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `flatIntoArray` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:253` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2908` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4629` |
| 0.0% | 1.1ms | 0.0% | 2.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10411` |
| 0.0% | 1.1ms | 0.0% | 9.6ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2694` |
| 0.0% | 1.1ms | 0.0% | 6.3ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2767` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `clearPlanScope` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/planScopeDriftStore.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `sentSteer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4463` |
| 0.0% | 1.1ms | 0.0% | 4.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11965` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:377` |
| 0.0% | 1.1ms | 0.0% | 3.4ms | `headsOwnTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4459` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isCacheCompaction` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/cacheCompaction.ts:13` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `markAgentProgressSource` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.1% | 26.6ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4191` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:103` |
| 0.0% | 1.1ms | 17.0% | 3.06s | `emit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11628` |
| 0.0% | 1.1ms | 0.0% | 4.5ms | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4997` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4575` |
| 0.0% | 1.1ms | 0.0% | 2.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4322` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `notedLiveShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3673` |
| 0.0% | 1.1ms | 0.0% | 2.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2428` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:981` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `end` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:379` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `fromAgent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2932` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isEmptyFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `afterSends` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4496` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `end` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:380` |
| 0.0% | 1.1ms | 0.0% | 4.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9950` |
| 0.0% | 1.1ms | 0.0% | 10.0ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4203` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `resultTokenSplit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/tokenSplit.ts:77` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2310` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `resultTokenSplit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/tokenSplit.ts:75` |
| 0.0% | 1.1ms | 0.0% | 5.2ms | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4633` |
| 0.0% | 1.1ms | 0.0% | 5.4ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4337` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10059` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `HoverPrefetch` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/hoverPrefetch.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `steerDialogueIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5067` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `footerAfter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 1.1ms | 0.0% | 3.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2519` |
| 0.0% | 1.1ms | 0.0% | 4.8ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2663` |
| 0.0% | 1.1ms | 0.0% | 11.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:998` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10808` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `usageStatsOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/usageStats.ts` |
| 0.0% | 1.1ms | 0.0% | 3.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10765` |
| 0.0% | 1.1ms | 0.0% | 2.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10478` |
| 0.0% | 1.1ms | 0.0% | 9.6ms | `shows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4861` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10877` |
| 0.0% | 1.1ms | 0.0% | 15.3ms | `offersShown` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/offer/offersShown.ts:19` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3914` |
| 0.0% | 1.1ms | 0.1% | 33.7ms | `visibleToolItems` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:21` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `tool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:473` |
| 0.0% | 1.1ms | 0.0% | 9.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:728` |
| 0.0% | 1.1ms | 0.0% | 2.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4195` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `backgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11187` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `lineCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4678` |
| 0.0% | 1.1ms | 0.0% | 4.4ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2919` |
| 0.0% | 1.1ms | 0.0% | 2.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2722` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 1.1ms | 0.0% | 4.3ms | `landSteer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11435` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:195` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9901` |
| 0.0% | 1.1ms | 0.0% | 10.2ms | `drawsNoWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5151` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `incomingContext` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:8734` |
| 0.0% | 1.1ms | 0.0% | 2.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10535` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10959` |
| 0.0% | 1.1ms | 0.0% | 13.4ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:254` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11903` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3348` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:589` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4930` |
| 0.0% | 1.1ms | 0.0% | 15.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10471` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `steeredAsk` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 5.2ms | `rowEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2947` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:374` |
| 0.0% | 1.1ms | 0.0% | 7.4ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2637` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:145` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `citeBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9470` |
| 0.0% | 1.1ms | 0.0% | 4.5ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3789` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `mixVersion` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 3.3ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:210` |
| 0.0% | 1.1ms | 0.0% | 15.4ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2571` |
| 0.0% | 1.1ms | 0.0% | 3.3ms | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:135` |
| 0.0% | 1.1ms | 0.0% | 2.2ms | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4641` |
| 0.0% | 1.1ms | 0.0% | 2.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12034` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isTerminal` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1473` |
| 0.0% | 1.1ms | 0.0% | 3.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12021` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `senderRecord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/senderIdentity.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `trimPreparedRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4860` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `noteChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:462` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `taskOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:144` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `promptRecorded` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/handedBack.ts:30` |
| 0.0% | 1.0ms | 0.1% | 32.0ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4973` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `drawn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:167` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4951` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10275` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `min` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 3.4ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:432` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `spanTimes` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:83` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `lineCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4679` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `deferLateSteers` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isFailed` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:222` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1146` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:175` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `memberKind` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:101` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1416` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isPlumbingCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/hiddenTools.ts` |
| 0.0% | 1.0ms | 0.0% | 14.2ms | `forEach` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `memberOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isEdit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `lateSteersLast` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1835` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `landSteer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.1% | 21.7ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2704` |
| 0.0% | 1.0ms | 0.0% | 3.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10479` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `followWindow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/i18n.ts:69` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:424` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `openFolds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1305` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `id` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:618` |
| 0.0% | 1.0ms | 0.0% | 2.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2963` |
| 0.0% | 1.0ms | 0.1% | 34.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10947` |
| 0.0% | 1.0ms | 0.1% | 19.9ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2571` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2667` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `steeredLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:839` |
| 0.0% | 1.0ms | 0.1% | 18.1ms | `member` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:65` |
| 0.0% | 1.0ms | 0.0% | 8.3ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4873` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `/\s+/` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 16.0ms | `renderRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3359` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isWorkedLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2014` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `/(?<!\S)(?:--body(?:-file)?\|--title\|-b\|-t)(?:=\|\s+)((?:\\[\s\S]\|"(?:[^"\\]\|\\.)*"\|'[^']*'\|[^\s\\;&\|()"'])+)/g` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 17.9ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1554` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4864` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `answeredInChat` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.1% | 29.4ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:335` |
| 0.0% | 1.0ms | 0.0% | 3.0ms | `turnArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1378` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:165` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:132` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:454` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9938` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `readMcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:66` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:324` |
| 0.0% | 1.0ms | 0.2% | 42.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11952` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1977` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceLiveState` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.0% | 3.5ms | `livesUnderHeader` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4148` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `stuckAttention` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/loopEpisode.ts:35` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `liveCompaction` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4417` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10565` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `endedTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3206` |
| 0.0% | 1.0ms | 0.1% | 22.3ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4866` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4552` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `promptRecorded` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/handedBack.ts:27` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `namedIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:873` |
| 0.0% | 1.0ms | 0.1% | 27.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10953` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:106` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:154` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4433` |
| 0.0% | 1.0ms | 0.0% | 3.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10889` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `suggestionFenced` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `stoppingOpens` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:8` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:170` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `keptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:100` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2720` |
| 0.0% | 1.0ms | 0.1% | 19.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11937` |
| 0.0% | 1.0ms | 0.2% | 49.8ms | `subsessionCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/subsessionCalls.ts:71` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isMuseTodoCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/hiddenTools.ts` |
| 0.0% | 1.0ms | 0.2% | 37.0ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:917` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11892` |
| 0.0% | 1.0ms | 0.0% | 2.2ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:400` |
| 0.0% | 1.0ms | 0.0% | 6.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1406` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2961` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `think` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4564` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `liveCompaction` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 3.4ms | `turnChangedFiles` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:372` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:970` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `turnTotals` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11279` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11153` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10719` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:323` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10066` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:275` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/thoughts.ts` |
| 0.0% | 1.0ms | 0.0% | 2.1ms | `turnChangedFiles` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:397` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10508` |
| 0.0% | 1.0ms | 0.0% | 4.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1973` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2699` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:342` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10671` |
| 0.0% | 1.0ms | 0.0% | 2.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11918` |
| 0.0% | 1.0ms | 0.0% | 1.9ms | `lastWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:153` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:146` |
| 0.0% | 1.0ms | 0.8% | 156.5ms | `withSubagentLines` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/runningTray.ts:448` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `hasTimestamp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/timestamps.ts` |
| 0.0% | 1.0ms | 1.1% | 213.4ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:405` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isOwnTurnLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1947` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `startsWith` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 6.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2472` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `wallSpan` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:165` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `changedFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `answeringPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1349` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10477` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `inputIsFresh` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/tokenSplit.ts:55` |
| 0.0% | 1.0ms | 0.1% | 30.3ms | `anonymous` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isFailed` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `statusEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2808` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isTurnPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:883` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `splitsFold` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1904` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `trim` | `[native code]` |
| 0.0% | 1.0ms | 4.1% | 754.4ms | `liveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3604` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:153` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 999us | 0.0% | 999us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2397` |
| 0.0% | 998us | 0.0% | 998us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11747` |
| 0.0% | 998us | 0.0% | 998us | `receivedAgentMessages` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2218` |
| 0.0% | 997us | 0.0% | 997us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11901` |
| 0.0% | 997us | 0.0% | 997us | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4208` |
| 0.0% | 995us | 0.0% | 995us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:641` |
| 0.0% | 995us | 0.0% | 995us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11983` |
| 0.0% | 993us | 0.0% | 993us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2479` |
| 0.0% | 992us | 0.0% | 992us | `transcriptGapScale` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/chatDisplay.ts:909` |
| 0.0% | 992us | 0.0% | 992us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:767` |
| 0.0% | 992us | 0.0% | 992us | `topsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1910` |
| 0.0% | 992us | 0.0% | 992us | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:138` |
| 0.0% | 990us | 0.0% | 990us | `autoResumeAttempt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/autoResumeStatus.ts:8` |
| 0.0% | 990us | 0.0% | 990us | `answeringPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1356` |
| 0.0% | 989us | 0.0% | 989us | `(anonymous)` | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/cjs/react.development.js:609` |
| 0.0% | 989us | 0.0% | 989us | `withSubagentLines` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/runningTray.ts:449` |
| 0.0% | 989us | 0.0% | 989us | `isContinuationFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2939` |
| 0.0% | 988us | 0.0% | 988us | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:36` |
| 0.0% | 988us | 0.0% | 988us | `footerWorkingGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:308` |
| 0.0% | 987us | 0.0% | 987us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2461` |
| 0.0% | 986us | 0.0% | 986us | `foregroundAgents` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4605` |
| 0.0% | 986us | 0.3% | 70.9ms | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:61` |
| 0.0% | 986us | 0.3% | 66.2ms | `shellCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:138` |
| 0.0% | 985us | 0.0% | 985us | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:345` |
| 0.0% | 984us | 0.0% | 984us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:833` |
| 0.0% | 984us | 0.0% | 15.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11921` |
| 0.0% | 984us | 0.0% | 984us | `join` | `[native code]` |
| 0.0% | 983us | 0.0% | 983us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2290` |
| 0.0% | 983us | 0.0% | 983us | `usageStatsOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/usageStats.ts:57` |
| 0.0% | 983us | 1.3% | 237.8ms | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:423` |
| 0.0% | 983us | 0.0% | 983us | `isStepRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 982us | 0.0% | 982us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 982us | 0.0% | 982us | `tool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:489` |
| 0.0% | 981us | 0.0% | 981us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3009` |
| 0.0% | 981us | 0.1% | 25.1ms | `member` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:66` |
| 0.0% | 981us | 0.0% | 981us | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 980us | 0.0% | 980us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2934` |
| 0.0% | 978us | 0.0% | 978us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10343` |
| 0.0% | 976us | 0.2% | 51.3ms | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4998` |
| 0.0% | 976us | 0.0% | 976us | `tailGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:393` |
| 0.0% | 975us | 0.0% | 975us | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 975us | 0.0% | 975us | `compactionOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:32` |
| 0.0% | 975us | 0.0% | 975us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11037` |
| 0.0% | 975us | 0.0% | 975us | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:41` |
| 0.0% | 975us | 0.0% | 975us | `sentByChief` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 973us | 0.0% | 973us | `citeBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9480` |
| 0.0% | 972us | 0.0% | 972us | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1600` |
| 0.0% | 971us | 0.1% | 23.6ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:187` |
| 0.0% | 970us | 0.0% | 970us | `isBeforeFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 970us | 0.0% | 970us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9577` |
| 0.0% | 969us | 0.0% | 969us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:864` |
| 0.0% | 967us | 0.0% | 967us | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:320` |
| 0.0% | 967us | 0.0% | 4.5ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:352` |
| 0.0% | 967us | 0.0% | 2.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2717` |
| 0.0% | 966us | 0.0% | 14.9ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9962` |
| 0.0% | 965us | 0.0% | 965us | `startsSession` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 965us | 0.0% | 1.9ms | `sendingTo` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4703` |
| 0.0% | 965us | 0.0% | 965us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2988` |
| 0.0% | 964us | 0.0% | 964us | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/composerStatusModel.ts:162` |
| 0.0% | 963us | 0.0% | 1.9ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10876` |
| 0.0% | 963us | 0.0% | 2.1ms | `promptRoot` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:18140` |
| 0.0% | 961us | 0.4% | 73.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10909` |
| 0.0% | 960us | 0.0% | 2.9ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:841` |
| 0.0% | 960us | 0.0% | 960us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5014` |
| 0.0% | 956us | 0.4% | 89.2ms | `turnFoldStyle` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:69` |
| 0.0% | 955us | 0.0% | 955us | `replySegment` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/records.ts` |
| 0.0% | 955us | 0.0% | 955us | `shownNoticeBody` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:74` |
| 0.0% | 955us | 0.0% | 955us | `foldsAsWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2168` |
| 0.0% | 954us | 0.0% | 954us | `pullRequestRowKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:453` |
| 0.0% | 954us | 0.0% | 954us | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3351` |
| 0.0% | 952us | 0.0% | 952us | `prompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:135` |
| 0.0% | 950us | 0.0% | 1.9ms | `noticeBody` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:217` |
| 0.0% | 950us | 0.0% | 950us | `reduceLiveState` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9073` |
| 0.0% | 948us | 0.0% | 4.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11986` |
| 0.0% | 948us | 0.0% | 948us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10712` |
| 0.0% | 948us | 0.0% | 2.9ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9925` |
| 0.0% | 948us | 0.0% | 948us | `visit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts` |
| 0.0% | 945us | 0.0% | 945us | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:25` |
| 0.0% | 943us | 0.0% | 16.4ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4868` |
| 0.0% | 943us | 0.0% | 4.3ms | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:133` |
| 0.0% | 942us | 0.0% | 942us | `cliHost` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` |
| 0.0% | 941us | 0.0% | 4.9ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10480` |
| 0.0% | 940us | 0.1% | 29.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2402` |
| 0.0% | 939us | 0.0% | 3.2ms | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:18` |
| 0.0% | 937us | 0.0% | 937us | `liveWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3849` |
| 0.0% | 935us | 0.0% | 935us | `execWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts` |
| 0.0% | 934us | 0.0% | 934us | `commandsFromUpdate` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/slashCommands.ts` |
| 0.0% | 933us | 0.0% | 933us | `liveModes` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/permissionModes.ts` |
| 0.0% | 932us | 0.0% | 932us | `line` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:154` |
| 0.0% | 931us | 0.0% | 931us | `endedBackgroundTurns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3260` |
| 0.0% | 929us | 0.0% | 929us | `footerEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 928us | 0.0% | 928us | `reduceLiveState` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9114` |
| 0.0% | 928us | 0.0% | 928us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10450` |
| 0.0% | 927us | 0.0% | 927us | `startedTasks` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/taskLines.ts:20` |
| 0.0% | 926us | 0.0% | 926us | `replace` | `[native code]` |
| 0.0% | 925us | 0.0% | 4.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10061` |
| 0.0% | 925us | 0.0% | 2.2ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1114` |
| 0.0% | 924us | 0.0% | 2.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10813` |
| 0.0% | 924us | 0.0% | 5.9ms | `earlierRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4831` |
| 0.0% | 924us | 0.0% | 15.8ms | `pauseAssistantSegment` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11580` |
| 0.0% | 924us | 0.0% | 4.3ms | `lineCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4694` |
| 0.0% | 924us | 0.0% | 924us | `foldedRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:171` |
| 0.0% | 924us | 0.0% | 924us | `runningCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4655` |
| 0.0% | 924us | 0.0% | 10.5ms | `tool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:494` |
| 0.0% | 923us | 0.0% | 923us | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:96` |
| 0.0% | 921us | 0.0% | 3.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12019` |
| 0.0% | 920us | 0.0% | 7.6ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2362` |
| 0.0% | 920us | 0.0% | 920us | `harnessWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:67` |
| 0.0% | 918us | 0.0% | 918us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12045` |
| 0.0% | 918us | 0.0% | 918us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10679` |
| 0.0% | 918us | 0.0% | 918us | `isStopped` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 917us | 0.0% | 917us | `ownSteerIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 916us | 0.0% | 916us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 915us | 0.0% | 915us | `showsTimestamp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/timestamps.ts` |
| 0.0% | 912us | 0.0% | 912us | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts` |
| 0.0% | 910us | 0.0% | 11.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:938` |
| 0.0% | 910us | 0.0% | 910us | `hidesContinuedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 905us | 0.0% | 905us | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4351` |
| 0.0% | 904us | 0.0% | 904us | `toolWalkthrough` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/walkthroughModel.ts:141` |
| 0.0% | 904us | 0.0% | 904us | `mcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:56` |
| 0.0% | 902us | 0.0% | 2.1ms | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:20` |
| 0.0% | 900us | 0.0% | 16.7ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10677` |
| 0.0% | 900us | 0.0% | 900us | `citeBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9472` |
| 0.0% | 899us | 0.0% | 899us | `bgDoneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/bgDoneNotice.ts` |
| 0.0% | 897us | 0.0% | 897us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3369` |
| 0.0% | 897us | 0.0% | 897us | `footerEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2958` |
| 0.0% | 896us | 0.0% | 896us | `/\.{3,}\|\u2026/g` | `[native code]` |
| 0.0% | 895us | 0.0% | 895us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10880` |
| 0.0% | 881us | 0.0% | 881us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2927` |

## Call Tree (Total Time)

| Total% | Total | Self% | Self | Function | Location |
|-------:|------:|------:|-----:|----------|----------|
| 97.5% | 17.56s | 0.0% | 3.3ms | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/scripts/measure/chat-sim-step-cost.ts:22` |
| 48.5% | 8.73s | 0.0% | 3.3ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:331` |
| 26.7% | 4.82s | 0.0% | 0us | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:323` |
| 21.0% | 3.79s | 0.3% | 58.9ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:347` |
| 17.2% | 3.11s | 0.0% | 0us | `seekReplay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:2251` |
| 17.0% | 3.06s | 0.0% | 1.1ms | `emit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11628` |
| 16.3% | 2.94s | 0.0% | 11.7ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4245` |
| 13.5% | 2.44s | 0.0% | 4.6ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11905` |
| 13.4% | 2.41s | 0.0% | 9.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:842` |
| 10.9% | 1.96s | 10.9% | 1.96s | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:913` |
| 10.0% | 1.81s | 0.0% | 12.4ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1484` |
| 9.3% | 1.69s | 0.0% | 2.3ms | `seekReplay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:2242` |
| 9.2% | 1.66s | 0.0% | 6.7ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9893` |
| 9.1% | 1.64s | 9.0% | 1.63s | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:956` |
| 6.4% | 1.16s | 6.3% | 1.14s | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:720` |
| 6.0% | 1.08s | 0.2% | 51.0ms | `notedLiveShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3670` |
| 5.7% | 1.04s | 5.7% | 1.04s | `slice` | `[native code]` |
| 5.1% | 919.4ms | 0.0% | 2.4ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4075` |
| 4.1% | 754.4ms | 0.0% | 1.0ms | `liveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3604` |
| 3.7% | 674.5ms | 0.0% | 2.2ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3799` |
| 3.6% | 653.3ms | 3.6% | 653.3ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4070` |
| 3.5% | 642.8ms | 3.5% | 642.8ms | `set` | `[native code]` |
| 3.5% | 640.5ms | 3.5% | 640.5ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4072` |
| 3.3% | 596.8ms | 3.3% | 596.8ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4073` |
| 2.8% | 517.7ms | 0.0% | 2.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:723` |
| 2.5% | 463.7ms | 2.5% | 451.6ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:839` |
| 2.4% | 433.2ms | 2.3% | 432.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:791` |
| 2.1% | 391.3ms | 2.1% | 388.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:958` |
| 2.0% | 370.4ms | 0.0% | 11.8ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3945` |
| 1.9% | 342.9ms | 1.9% | 342.9ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:793` |
| 1.7% | 321.5ms | 0.9% | 173.0ms | `filter` | `[native code]` |
| 1.7% | 308.4ms | 0.0% | 0us | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:914` |
| 1.6% | 288.7ms | 0.0% | 5.8ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4081` |
| 1.5% | 285.5ms | 0.0% | 2.2ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4086` |
| 1.5% | 278.0ms | 0.0% | 6.3ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:301` |
| 1.5% | 277.2ms | 1.5% | 277.2ms | `copyDataProperties` | `[native code]` |
| 1.4% | 264.6ms | 0.0% | 3.6ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:650` |
| 1.4% | 261.6ms | 1.4% | 261.6ms | `subarray` | `[native code]` |
| 1.4% | 259.8ms | 0.0% | 1.1ms | `pullRequestRowKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:452` |
| 1.4% | 258.3ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11034` |
| 1.4% | 258.0ms | 0.0% | 9.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9965` |
| 1.3% | 245.4ms | 0.0% | 4.2ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4085` |
| 1.3% | 237.8ms | 0.0% | 983us | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:423` |
| 1.3% | 235.3ms | 0.0% | 6.4ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4307` |
| 1.2% | 224.0ms | 1.2% | 224.0ms | `(program)` | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/index.js:1` |
| 1.2% | 217.0ms | 0.0% | 4.5ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:386` |
| 1.2% | 216.1ms | 0.0% | 2.4ms | `nextSeq` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:944` |
| 1.1% | 213.4ms | 0.0% | 1.0ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:405` |
| 1.1% | 202.1ms | 0.0% | 0us | `cachedToolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:358` |
| 1.0% | 187.0ms | 0.1% | 20.9ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:726` |
| 1.0% | 180.7ms | 0.3% | 70.3ms | `some` | `[native code]` |
| 0.9% | 175.2ms | 0.0% | 17.5ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4403` |
| 0.9% | 175.0ms | 0.0% | 0us | `notedLiveShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3675` |
| 0.9% | 175.0ms | 0.1% | 18.8ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3652` |
| 0.9% | 168.6ms | 0.0% | 3.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:724` |
| 0.9% | 168.3ms | 0.9% | 168.3ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:54` |
| 0.8% | 160.7ms | 0.0% | 3.2ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:332` |
| 0.8% | 158.0ms | 0.0% | 7.8ms | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1902` |
| 0.8% | 156.5ms | 0.0% | 1.0ms | `withSubagentLines` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/runningTray.ts:448` |
| 0.8% | 155.8ms | 0.0% | 4.3ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1564` |
| 0.8% | 148.5ms | 0.0% | 7.7ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:725` |
| 0.7% | 140.3ms | 0.0% | 0us | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:471` |
| 0.7% | 133.4ms | 0.0% | 15.0ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3972` |
| 0.7% | 132.7ms | 0.4% | 87.4ms | `rowEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2946` |
| 0.6% | 121.8ms | 0.0% | 2.2ms | `pullRequestSourceCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:136` |
| 0.6% | 121.8ms | 0.0% | 0us | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:199` |
| 0.6% | 121.3ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10600` |
| 0.6% | 120.6ms | 0.6% | 120.6ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4071` |
| 0.6% | 118.7ms | 0.0% | 1.2ms | `runIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:126` |
| 0.6% | 118.3ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10996` |
| 0.6% | 109.3ms | 0.0% | 15.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4323` |
| 0.5% | 107.8ms | 0.0% | 6.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:676` |
| 0.5% | 102.9ms | 0.0% | 3.2ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:375` |
| 0.5% | 100.4ms | 0.0% | 6.5ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1608` |
| 0.5% | 98.0ms | 0.3% | 65.1ms | `find` | `[native code]` |
| 0.5% | 96.5ms | 0.2% | 51.5ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:212` |
| 0.5% | 96.4ms | 0.3% | 60.2ms | `hasTimestamp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/timestamps.ts:20` |
| 0.5% | 96.1ms | 0.0% | 1.1ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4083` |
| 0.5% | 92.4ms | 0.0% | 3.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:769` |
| 0.5% | 91.0ms | 0.0% | 0us | `settleCompactions` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11454` |
| 0.5% | 91.0ms | 0.0% | 2.0ms | `nextSeq` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:945` |
| 0.5% | 90.6ms | 0.0% | 2.1ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:919` |
| 0.4% | 89.2ms | 0.0% | 956us | `turnFoldStyle` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:69` |
| 0.4% | 87.0ms | 0.1% | 32.6ms | `agentKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/shared/agentKey.ts:4` |
| 0.4% | 83.0ms | 0.0% | 15.8ms | `flatIntoArrayWithCallback` | `[native code]` |
| 0.4% | 82.1ms | 0.0% | 10.1ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:331` |
| 0.4% | 80.4ms | 0.4% | 80.4ms | `Set` | `[native code]` |
| 0.4% | 78.2ms | 0.0% | 1.8ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2435` |
| 0.4% | 78.1ms | 0.1% | 32.5ms | `turnArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1375` |
| 0.4% | 76.5ms | 0.4% | 76.5ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:94` |
| 0.4% | 73.7ms | 0.0% | 0us | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/scripts/measure/chat-sim-step-cost.ts:11` |
| 0.4% | 73.4ms | 0.0% | 961us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10909` |
| 0.3% | 70.9ms | 0.0% | 986us | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:61` |
| 0.3% | 69.5ms | 0.3% | 69.5ms | `withTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:69` |
| 0.3% | 69.4ms | 0.0% | 3.4ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:258` |
| 0.3% | 68.7ms | 0.0% | 11.6ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4209` |
| 0.3% | 68.6ms | 0.0% | 14.1ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:505` |
| 0.3% | 67.1ms | 0.3% | 67.1ms | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.3% | 66.2ms | 0.0% | 986us | `shellCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:138` |
| 0.3% | 66.0ms | 0.3% | 66.0ms | `messageRunFoldLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:240` |
| 0.3% | 65.5ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10664` |
| 0.3% | 65.4ms | 0.0% | 9.7ms | `flatMap` | `[native code]` |
| 0.3% | 61.9ms | 0.0% | 4.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2590` |
| 0.3% | 61.2ms | 0.1% | 30.6ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1648` |
| 0.3% | 60.0ms | 0.0% | 2.0ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:207` |
| 0.3% | 59.7ms | 0.1% | 22.9ms | `findIndex` | `[native code]` |
| 0.3% | 59.0ms | 0.3% | 59.0ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:622` |
| 0.3% | 58.5ms | 0.0% | 0us | `dated` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4553` |
| 0.3% | 56.1ms | 0.0% | 0us | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:27` |
| 0.3% | 55.5ms | 0.0% | 8.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2295` |
| 0.2% | 53.9ms | 0.0% | 1.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1505` |
| 0.2% | 53.9ms | 0.2% | 44.7ms | `isBareAgentText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:22` |
| 0.2% | 53.7ms | 0.2% | 53.7ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:549` |
| 0.2% | 52.4ms | 0.0% | 2.3ms | `shapeAs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3942` |
| 0.2% | 52.3ms | 0.0% | 1.2ms | `startedTasks` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/taskLines.ts:22` |
| 0.2% | 51.8ms | 0.0% | 2.2ms | `foldSegments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1966` |
| 0.2% | 51.3ms | 0.0% | 976us | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4998` |
| 0.2% | 51.0ms | 0.0% | 0us | `startOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/taskLines.ts:33` |
| 0.2% | 50.9ms | 0.0% | 0us | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3787` |
| 0.2% | 49.8ms | 0.0% | 1.0ms | `subsessionCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/subsessionCalls.ts:71` |
| 0.2% | 49.7ms | 0.2% | 49.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.2% | 48.9ms | 0.0% | 5.6ms | `joins` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:265` |
| 0.2% | 48.9ms | 0.0% | 0us | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:270` |
| 0.2% | 48.0ms | 0.2% | 48.0ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:623` |
| 0.2% | 47.3ms | 0.0% | 0us | `answerAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1807` |
| 0.2% | 46.4ms | 0.0% | 0us | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:495` |
| 0.2% | 44.6ms | 0.0% | 6.3ms | `hidesEveryCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:30` |
| 0.2% | 44.3ms | 0.0% | 15.8ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3787` |
| 0.2% | 44.0ms | 0.0% | 0us | `keepsRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4885` |
| 0.2% | 43.2ms | 0.0% | 2.2ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4876` |
| 0.2% | 43.0ms | 0.0% | 4.8ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2359` |
| 0.2% | 42.3ms | 0.0% | 1.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11952` |
| 0.2% | 41.9ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10884` |
| 0.2% | 41.5ms | 0.0% | 0us | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/i18n.ts:57` |
| 0.2% | 41.5ms | 0.0% | 0us | `resolveLanguage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/pages/shared/i18n.ts:18` |
| 0.2% | 41.2ms | 0.2% | 41.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1549` |
| 0.2% | 41.1ms | 0.0% | 9.8ms | `every` | `[native code]` |
| 0.2% | 40.7ms | 0.0% | 1.2ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:202` |
| 0.2% | 40.6ms | 0.1% | 29.8ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4350` |
| 0.2% | 40.6ms | 0.0% | 16.2ms | `steeredLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4056` |
| 0.2% | 40.3ms | 0.1% | 21.6ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4413` |
| 0.2% | 40.0ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1504` |
| 0.2% | 39.9ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2481` |
| 0.2% | 39.8ms | 0.0% | 2.0ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:513` |
| 0.2% | 39.3ms | 0.1% | 18.5ms | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1904` |
| 0.2% | 39.2ms | 0.0% | 0us | `agentRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:108` |
| 0.2% | 39.2ms | 0.2% | 39.2ms | `rowMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:230` |
| 0.2% | 38.1ms | 0.2% | 38.1ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1606` |
| 0.2% | 37.7ms | 0.1% | 23.4ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4312` |
| 0.2% | 37.5ms | 0.0% | 2.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:202` |
| 0.2% | 37.4ms | 0.2% | 37.4ms | `assign` | `[native code]` |
| 0.2% | 37.3ms | 0.2% | 37.3ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:47` |
| 0.2% | 37.2ms | 0.0% | 3.2ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3935` |
| 0.2% | 37.0ms | 0.0% | 1.0ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:917` |
| 0.2% | 36.7ms | 0.1% | 18.9ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1511` |
| 0.2% | 36.5ms | 0.1% | 18.3ms | `map` | `[native code]` |
| 0.2% | 36.2ms | 0.0% | 0us | `mcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:54` |
| 0.2% | 36.1ms | 0.2% | 36.1ms | `Date` | `[native code]` |
| 0.1% | 36.0ms | 0.1% | 35.0ms | `pageShown` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:18150` |
| 0.1% | 36.0ms | 0.0% | 0us | `emit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11622` |
| 0.1% | 35.2ms | 0.1% | 35.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1442` |
| 0.1% | 35.1ms | 0.0% | 0us | `readMcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:69` |
| 0.1% | 35.1ms | 0.0% | 2.1ms | `parseJSON` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:584` |
| 0.1% | 35.0ms | 0.0% | 0us | `note` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4555` |
| 0.1% | 34.4ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10947` |
| 0.1% | 34.3ms | 0.1% | 34.3ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 0.1% | 34.1ms | 0.1% | 19.5ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4432` |
| 0.1% | 33.7ms | 0.0% | 1.1ms | `visibleToolItems` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:21` |
| 0.1% | 33.4ms | 0.1% | 18.4ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1460` |
| 0.1% | 33.2ms | 0.0% | 4.4ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2792` |
| 0.1% | 32.9ms | 0.1% | 32.9ms | `parse` | `[native code]` |
| 0.1% | 32.8ms | 0.0% | 5.9ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:703` |
| 0.1% | 32.5ms | 0.1% | 32.5ms | `noteNotRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:128` |
| 0.1% | 32.2ms | 0.1% | 31.1ms | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2016` |
| 0.1% | 32.1ms | 0.0% | 8.5ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4572` |
| 0.1% | 32.1ms | 0.1% | 32.1ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:10` |
| 0.1% | 32.0ms | 0.0% | 13.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4429` |
| 0.1% | 32.0ms | 0.0% | 1.0ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4973` |
| 0.1% | 31.4ms | 0.0% | 0us | `showsTimestamp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/timestamps.ts:33` |
| 0.1% | 30.7ms | 0.0% | 2.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:974` |
| 0.1% | 30.4ms | 0.1% | 30.4ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:560` |
| 0.1% | 30.3ms | 0.1% | 30.3ms | `statusEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.1% | 30.3ms | 0.0% | 0us | `require` | `[native code]` |
| 0.1% | 30.3ms | 0.0% | 0us | `bound require` | `[native code]` |
| 0.1% | 30.3ms | 0.0% | 1.0ms | `anonymous` | `[native code]` |
| 0.1% | 30.3ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10380` |
| 0.1% | 30.1ms | 0.0% | 7.8ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:96` |
| 0.1% | 29.8ms | 0.0% | 0us | `shape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4946` |
| 0.1% | 29.7ms | 0.0% | 9.9ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4210` |
| 0.1% | 29.4ms | 0.0% | 6.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:986` |
| 0.1% | 29.4ms | 0.0% | 1.0ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:335` |
| 0.1% | 29.3ms | 0.1% | 29.3ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1631` |
| 0.1% | 29.2ms | 0.0% | 1.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:768` |
| 0.1% | 29.2ms | 0.0% | 940us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2402` |
| 0.1% | 29.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10678` |
| 0.1% | 28.6ms | 0.0% | 6.6ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4583` |
| 0.1% | 28.3ms | 0.1% | 28.3ms | `note` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowUpdates.ts:19` |
| 0.1% | 28.3ms | 0.0% | 0us | `(anonymous)` | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/cjs/react-jsx-runtime.development.js:350` |
| 0.1% | 28.3ms | 0.1% | 28.3ms | `(anonymous)` | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/cjs/react-jsx-runtime.development.js` |
| 0.1% | 28.3ms | 0.0% | 0us | `(anonymous)` | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/jsx-runtime.js:6` |
| 0.1% | 28.2ms | 0.0% | 12.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:948` |
| 0.1% | 27.9ms | 0.1% | 18.4ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4885` |
| 0.1% | 27.8ms | 0.0% | 2.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2574` |
| 0.1% | 27.6ms | 0.1% | 27.6ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:42` |
| 0.1% | 27.6ms | 0.0% | 12.6ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:774` |
| 0.1% | 27.5ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10597` |
| 0.1% | 27.5ms | 0.0% | 9.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:801` |
| 0.1% | 27.2ms | 0.0% | 0us | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3948` |
| 0.1% | 27.2ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10953` |
| 0.1% | 27.0ms | 0.1% | 27.0ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:298` |
| 0.1% | 27.0ms | 0.0% | 16.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10783` |
| 0.1% | 26.7ms | 0.1% | 26.7ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.1% | 26.6ms | 0.0% | 1.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4191` |
| 0.1% | 26.4ms | 0.0% | 14.6ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2290` |
| 0.1% | 26.2ms | 0.1% | 26.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:499` |
| 0.1% | 25.6ms | 0.0% | 1.1ms | `repliesIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2066` |
| 0.1% | 25.6ms | 0.0% | 7.9ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:503` |
| 0.1% | 25.5ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11021` |
| 0.1% | 25.4ms | 0.1% | 25.4ms | `gridScale` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:119` |
| 0.1% | 25.1ms | 0.0% | 2.2ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:499` |
| 0.1% | 25.1ms | 0.0% | 981us | `member` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:66` |
| 0.1% | 24.8ms | 0.1% | 24.8ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:257` |
| 0.1% | 24.7ms | 0.0% | 0us | `firstDateUnchanged` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:597` |
| 0.1% | 24.6ms | 0.0% | 10.2ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4877` |
| 0.1% | 24.5ms | 0.1% | 22.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12008` |
| 0.1% | 24.3ms | 0.1% | 18.5ms | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/scripts/measure/chat-sim-step-cost.ts:23` |
| 0.1% | 24.3ms | 0.0% | 2.0ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1453` |
| 0.1% | 24.2ms | 0.0% | 2.4ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3968` |
| 0.1% | 24.1ms | 0.1% | 24.1ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:499` |
| 0.1% | 24.1ms | 0.1% | 24.1ms | `isQuietThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/thoughts.ts:28` |
| 0.1% | 24.1ms | 0.1% | 20.5ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3957` |
| 0.1% | 23.9ms | 0.1% | 23.9ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts` |
| 0.1% | 23.8ms | 0.0% | 0us | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/scripts/measure/chat-sim-step-cost.ts:12` |
| 0.1% | 23.6ms | 0.0% | 971us | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:187` |
| 0.1% | 23.5ms | 0.0% | 0us | `outside` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2766` |
| 0.1% | 23.4ms | 0.0% | 2.4ms | `endAssistantSegment` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11609` |
| 0.1% | 23.3ms | 0.0% | 17.5ms | `shellCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:8` |
| 0.1% | 23.2ms | 0.1% | 21.9ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9917` |
| 0.1% | 22.8ms | 0.1% | 20.9ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2360` |
| 0.1% | 22.7ms | 0.0% | 0us | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1900` |
| 0.1% | 22.6ms | 0.1% | 19.3ms | `isWorkNarration` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5008` |
| 0.1% | 22.6ms | 0.1% | 22.6ms | `stringify` | `[native code]` |
| 0.1% | 22.6ms | 0.1% | 22.6ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts` |
| 0.1% | 22.3ms | 0.1% | 22.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11922` |
| 0.1% | 22.3ms | 0.0% | 1.0ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4866` |
| 0.1% | 22.1ms | 0.1% | 22.1ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:311` |
| 0.1% | 22.0ms | 0.1% | 22.0ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:334` |
| 0.1% | 21.9ms | 0.1% | 21.9ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4324` |
| 0.1% | 21.7ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2704` |
| 0.1% | 21.5ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1534` |
| 0.1% | 21.5ms | 0.0% | 2.4ms | `runIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:127` |
| 0.1% | 21.4ms | 0.0% | 3.4ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3917` |
| 0.1% | 21.3ms | 0.0% | 6.7ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:167` |
| 0.1% | 21.3ms | 0.1% | 21.3ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/shared/rowMemo.ts:38` |
| 0.1% | 21.0ms | 0.1% | 21.0ms | `settingArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/hostSettings.ts:62` |
| 0.1% | 20.9ms | 0.1% | 20.9ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4408` |
| 0.1% | 20.7ms | 0.0% | 8.6ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:518` |
| 0.1% | 20.7ms | 0.1% | 20.7ms | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:530` |
| 0.1% | 20.6ms | 0.0% | 1.2ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4322` |
| 0.1% | 20.6ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2440` |
| 0.1% | 20.6ms | 0.0% | 16.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11987` |
| 0.1% | 20.4ms | 0.1% | 20.4ms | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:31` |
| 0.1% | 20.2ms | 0.1% | 20.2ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:139` |
| 0.1% | 20.2ms | 0.0% | 2.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11029` |
| 0.1% | 20.2ms | 0.0% | 2.3ms | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:850` |
| 0.1% | 20.0ms | 0.1% | 20.0ms | `sort` | `[native code]` |
| 0.1% | 19.9ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2571` |
| 0.1% | 19.9ms | 0.0% | 4.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12012` |
| 0.1% | 19.7ms | 0.0% | 0us | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:513` |
| 0.1% | 19.6ms | 0.0% | 0us | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4406` |
| 0.1% | 19.5ms | 0.0% | 1.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1406` |
| 0.1% | 19.5ms | 0.0% | 1.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11937` |
| 0.1% | 19.1ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2897` |
| 0.1% | 19.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11046` |
| 0.1% | 19.0ms | 0.0% | 12.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11955` |
| 0.1% | 18.9ms | 0.1% | 18.9ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:177` |
| 0.1% | 18.8ms | 0.1% | 18.8ms | `cloneObject` | `[native code]` |
| 0.1% | 18.7ms | 0.0% | 14.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11938` |
| 0.1% | 18.6ms | 0.0% | 12.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12017` |
| 0.1% | 18.6ms | 0.1% | 18.6ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:517` |
| 0.1% | 18.6ms | 0.0% | 15.5ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowChanges.ts:31` |
| 0.1% | 18.5ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2439` |
| 0.1% | 18.5ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10647` |
| 0.1% | 18.4ms | 0.1% | 18.4ms | `seekReplay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.1% | 18.4ms | 0.1% | 18.4ms | `(unknown)` | `[native code]` |
| 0.1% | 18.2ms | 0.0% | 5.4ms | `noticeUnderFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1956` |
| 0.1% | 18.1ms | 0.0% | 1.0ms | `member` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:65` |
| 0.1% | 18.0ms | 0.1% | 18.0ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:165` |
| 0.0% | 18.0ms | 0.0% | 18.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4315` |
| 0.0% | 17.9ms | 0.0% | 1.0ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1554` |
| 0.0% | 17.9ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10721` |
| 0.0% | 17.8ms | 0.0% | 2.2ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:169` |
| 0.0% | 17.8ms | 0.0% | 13.3ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4435` |
| 0.0% | 17.7ms | 0.0% | 17.7ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9884` |
| 0.0% | 17.7ms | 0.0% | 15.5ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:132` |
| 0.0% | 17.7ms | 0.0% | 0us | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:853` |
| 0.0% | 17.6ms | 0.0% | 12.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11882` |
| 0.0% | 17.6ms | 0.0% | 4.5ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1457` |
| 0.0% | 17.5ms | 0.0% | 1.1ms | `incomingPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:366` |
| 0.0% | 17.3ms | 0.0% | 17.3ms | `replyFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:316` |
| 0.0% | 17.3ms | 0.0% | 13.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12000` |
| 0.0% | 17.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2781` |
| 0.0% | 17.2ms | 0.0% | 17.2ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts` |
| 0.0% | 17.1ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2403` |
| 0.0% | 17.1ms | 0.0% | 3.1ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4570` |
| 0.0% | 17.0ms | 0.0% | 17.0ms | `push` | `[native code]` |
| 0.0% | 17.0ms | 0.0% | 17.0ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:176` |
| 0.0% | 16.9ms | 0.0% | 2.1ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3796` |
| 0.0% | 16.9ms | 0.0% | 0us | `cutLongRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/runParts.ts:32` |
| 0.0% | 16.9ms | 0.0% | 16.9ms | `runParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/runParts.ts:50` |
| 0.0% | 16.7ms | 0.0% | 900us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10677` |
| 0.0% | 16.6ms | 0.0% | 8.9ms | `drawsNothing` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2871` |
| 0.0% | 16.4ms | 0.0% | 943us | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4868` |
| 0.0% | 16.3ms | 0.0% | 2.2ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:145` |
| 0.0% | 16.3ms | 0.0% | 16.3ms | `get` | `[native code]` |
| 0.0% | 16.2ms | 0.0% | 0us | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4194` |
| 0.0% | 16.2ms | 0.0% | 7.0ms | `continuationStart` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4243` |
| 0.0% | 16.1ms | 0.0% | 16.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:955` |
| 0.0% | 16.0ms | 0.0% | 0us | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3923` |
| 0.0% | 16.0ms | 0.0% | 1.0ms | `renderRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3359` |
| 0.0% | 15.9ms | 0.0% | 15.9ms | `add` | `[native code]` |
| 0.0% | 15.9ms | 0.0% | 0us | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:515` |
| 0.0% | 15.9ms | 0.0% | 0us | `publishedSubagentViews` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:15989` |
| 0.0% | 15.8ms | 0.0% | 8.1ms | `appendThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:317` |
| 0.0% | 15.8ms | 0.0% | 924us | `pauseAssistantSegment` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11580` |
| 0.0% | 15.8ms | 0.0% | 0us | `say` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:320` |
| 0.0% | 15.7ms | 0.0% | 984us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11921` |
| 0.0% | 15.5ms | 0.0% | 0us | `claudeInPlace` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:67` |
| 0.0% | 15.5ms | 0.0% | 0us | `turnFoldStyle` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:70` |
| 0.0% | 15.4ms | 0.0% | 15.4ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:363` |
| 0.0% | 15.4ms | 0.0% | 11.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11991` |
| 0.0% | 15.4ms | 0.0% | 1.2ms | `shownQueue` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:13930` |
| 0.0% | 15.4ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2571` |
| 0.0% | 15.3ms | 0.0% | 0us | `think` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4562` |
| 0.0% | 15.3ms | 0.0% | 0us | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:309` |
| 0.0% | 15.3ms | 0.0% | 15.3ms | `putOrder` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:48` |
| 0.0% | 15.3ms | 0.0% | 1.1ms | `offersShown` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/offer/offersShown.ts:19` |
| 0.0% | 15.2ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10471` |
| 0.0% | 15.1ms | 0.0% | 15.1ms | `headsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1935` |
| 0.0% | 15.0ms | 0.0% | 15.0ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:95` |
| 0.0% | 15.0ms | 0.0% | 3.2ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:98` |
| 0.0% | 15.0ms | 0.0% | 4.5ms | `out` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2565` |
| 0.0% | 14.9ms | 0.0% | 966us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9962` |
| 0.0% | 14.8ms | 0.0% | 14.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12022` |
| 0.0% | 14.7ms | 0.0% | 0us | `livesUnderHeader` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4147` |
| 0.0% | 14.7ms | 0.0% | 10.2ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4569` |
| 0.0% | 14.4ms | 0.0% | 6.5ms | `isReply` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1870` |
| 0.0% | 14.4ms | 0.0% | 14.4ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:48` |
| 0.0% | 14.3ms | 0.0% | 14.3ms | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:586` |
| 0.0% | 14.3ms | 0.0% | 12.2ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:144` |
| 0.0% | 14.2ms | 0.0% | 5.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11985` |
| 0.0% | 14.2ms | 0.0% | 14.2ms | `withTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts` |
| 0.0% | 14.2ms | 0.0% | 1.0ms | `forEach` | `[native code]` |
| 0.0% | 14.2ms | 0.0% | 0us | `latestRunSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4922` |
| 0.0% | 14.2ms | 0.0% | 2.0ms | `steps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4908` |
| 0.0% | 14.1ms | 0.0% | 5.5ms | `foldsInOrder` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5197` |
| 0.0% | 14.1ms | 0.0% | 14.1ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1645` |
| 0.0% | 13.9ms | 0.0% | 13.9ms | `statusEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2801` |
| 0.0% | 13.8ms | 0.0% | 13.8ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:414` |
| 0.0% | 13.8ms | 0.0% | 11.2ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:187` |
| 0.0% | 13.7ms | 0.0% | 13.7ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4294` |
| 0.0% | 13.5ms | 0.0% | 3.7ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:132` |
| 0.0% | 13.4ms | 0.0% | 1.1ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:254` |
| 0.0% | 13.3ms | 0.0% | 2.4ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4578` |
| 0.0% | 13.3ms | 0.0% | 5.3ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:320` |
| 0.0% | 13.3ms | 0.0% | 8.9ms | `hasMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:6` |
| 0.0% | 13.3ms | 0.0% | 0us | `visit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:29` |
| 0.0% | 13.3ms | 0.0% | 8.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11932` |
| 0.0% | 13.1ms | 0.0% | 13.1ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:343` |
| 0.0% | 13.1ms | 0.0% | 2.2ms | `transcriptLineRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:45` |
| 0.0% | 13.1ms | 0.0% | 0us | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4193` |
| 0.0% | 13.0ms | 0.0% | 13.0ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3352` |
| 0.0% | 12.9ms | 0.0% | 11.9ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:128` |
| 0.0% | 12.7ms | 0.0% | 12.7ms | `get` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/shared/rowMemo.ts` |
| 0.0% | 12.6ms | 0.0% | 12.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10060` |
| 0.0% | 12.6ms | 0.0% | 12.6ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11957` |
| 0.0% | 12.6ms | 0.0% | 12.6ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:52` |
| 0.0% | 12.5ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10993` |
| 0.0% | 12.4ms | 0.0% | 0us | `tailGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:392` |
| 0.0% | 12.4ms | 0.0% | 12.4ms | `liveGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:75` |
| 0.0% | 12.4ms | 0.0% | 2.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4242` |
| 0.0% | 12.3ms | 0.0% | 12.3ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:191` |
| 0.0% | 12.3ms | 0.0% | 4.6ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2309` |
| 0.0% | 12.3ms | 0.0% | 10.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12005` |
| 0.0% | 12.3ms | 0.0% | 11.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11953` |
| 0.0% | 12.3ms | 0.0% | 12.3ms | `emit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11619` |
| 0.0% | 12.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10942` |
| 0.0% | 12.2ms | 0.0% | 12.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10984` |
| 0.0% | 12.1ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11920` |
| 0.0% | 12.1ms | 0.0% | 3.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11951` |
| 0.0% | 12.1ms | 0.0% | 12.1ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1644` |
| 0.0% | 12.0ms | 0.0% | 4.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:869` |
| 0.0% | 12.0ms | 0.0% | 12.0ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:300` |
| 0.0% | 12.0ms | 0.0% | 7.5ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4434` |
| 0.0% | 11.9ms | 0.0% | 11.9ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1166` |
| 0.0% | 11.8ms | 0.0% | 10.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12031` |
| 0.0% | 11.8ms | 0.0% | 7.6ms | `withoutDrafts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3580` |
| 0.0% | 11.8ms | 0.0% | 8.5ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:201` |
| 0.0% | 11.7ms | 0.0% | 10.8ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:184` |
| 0.0% | 11.7ms | 0.0% | 3.1ms | `prevDrawnRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2889` |
| 0.0% | 11.6ms | 0.0% | 2.4ms | `mcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:43` |
| 0.0% | 11.6ms | 0.0% | 1.2ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9887` |
| 0.0% | 11.5ms | 0.0% | 10.3ms | `noteNotRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:129` |
| 0.0% | 11.5ms | 0.0% | 11.5ms | `WeakRef` | `[native code]` |
| 0.0% | 11.5ms | 0.0% | 1.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11925` |
| 0.0% | 11.5ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2398` |
| 0.0% | 11.4ms | 0.0% | 11.4ms | `lineCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 11.4ms | 0.0% | 11.4ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:46` |
| 0.0% | 11.4ms | 0.0% | 9.4ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:506` |
| 0.0% | 11.4ms | 0.0% | 11.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:770` |
| 0.0% | 11.4ms | 0.0% | 8.9ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11897` |
| 0.0% | 11.4ms | 0.0% | 10.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11961` |
| 0.0% | 11.3ms | 0.0% | 11.3ms | `includes` | `[native code]` |
| 0.0% | 11.3ms | 0.0% | 10.2ms | `startsSession` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1415` |
| 0.0% | 11.3ms | 0.0% | 11.3ms | `publishRowSeq` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:104` |
| 0.0% | 11.3ms | 0.0% | 0us | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:915` |
| 0.0% | 11.3ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:998` |
| 0.0% | 11.3ms | 0.0% | 3.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10879` |
| 0.0% | 11.2ms | 0.0% | 11.2ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:177` |
| 0.0% | 11.1ms | 0.0% | 4.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:867` |
| 0.0% | 11.1ms | 0.0% | 11.1ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:40` |
| 0.0% | 11.1ms | 0.0% | 9.0ms | `chunked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:44` |
| 0.0% | 11.1ms | 0.0% | 910us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:938` |
| 0.0% | 11.1ms | 0.0% | 6.9ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4172` |
| 0.0% | 11.1ms | 0.0% | 0us | `isFinalAnswer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1871` |
| 0.0% | 11.1ms | 0.0% | 0us | `nextDrawnRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2874` |
| 0.0% | 11.0ms | 0.0% | 0us | `repliesIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2070` |
| 0.0% | 11.0ms | 0.0% | 11.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10866` |
| 0.0% | 11.0ms | 0.0% | 9.9ms | `markAgentProgressSource` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:106` |
| 0.0% | 11.0ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2414` |
| 0.0% | 10.9ms | 0.0% | 10.9ms | `pullRequestRowKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 10.9ms | 0.0% | 10.9ms | `rowAirLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:37` |
| 0.0% | 10.8ms | 0.0% | 2.1ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:504` |
| 0.0% | 10.8ms | 0.0% | 10.8ms | `LINE` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 10.7ms | 0.0% | 10.7ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4567` |
| 0.0% | 10.5ms | 0.0% | 924us | `tool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:494` |
| 0.0% | 10.4ms | 0.0% | 10.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11928` |
| 0.0% | 10.4ms | 0.0% | 7.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12013` |
| 0.0% | 10.4ms | 0.0% | 10.4ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10993` |
| 0.0% | 10.3ms | 0.0% | 0us | `onlyQuietThoughts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:3459` |
| 0.0% | 10.2ms | 0.0% | 1.1ms | `drawsNoWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5151` |
| 0.0% | 10.2ms | 0.0% | 2.5ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:208` |
| 0.0% | 10.2ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2891` |
| 0.0% | 10.1ms | 0.0% | 10.1ms | `liveWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 10.1ms | 0.0% | 0us | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:550` |
| 0.0% | 10.1ms | 0.0% | 10.1ms | `Symbol` | `[native code]` |
| 0.0% | 10.1ms | 0.0% | 5.8ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9926` |
| 0.0% | 10.0ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1443` |
| 0.0% | 10.0ms | 0.0% | 10.0ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:85` |
| 0.0% | 10.0ms | 0.0% | 1.1ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4203` |
| 0.0% | 10.0ms | 0.0% | 10.0ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 10.0ms | 0.0% | 0us | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4577` |
| 0.0% | 9.9ms | 0.0% | 1.2ms | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:849` |
| 0.0% | 9.9ms | 0.0% | 2.1ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:303` |
| 0.0% | 9.9ms | 0.0% | 7.9ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4203` |
| 0.0% | 9.9ms | 0.0% | 8.8ms | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4996` |
| 0.0% | 9.8ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4203` |
| 0.0% | 9.8ms | 0.0% | 7.6ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:514` |
| 0.0% | 9.8ms | 0.0% | 4.5ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:948` |
| 0.0% | 9.7ms | 0.0% | 3.3ms | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4624` |
| 0.0% | 9.7ms | 0.0% | 9.7ms | `lateSteersLast` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 9.7ms | 0.0% | 9.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11976` |
| 0.0% | 9.7ms | 0.0% | 9.7ms | `storedOverrides` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:76` |
| 0.0% | 9.6ms | 0.0% | 6.1ms | `update` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:37` |
| 0.0% | 9.6ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2694` |
| 0.0% | 9.6ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:3459` |
| 0.0% | 9.6ms | 0.0% | 0us | `latestRunSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4916` |
| 0.0% | 9.6ms | 0.0% | 1.1ms | `shows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4861` |
| 0.0% | 9.5ms | 0.0% | 9.5ms | `latestRunSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 9.4ms | 0.0% | 1.9ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4218` |
| 0.0% | 9.3ms | 0.0% | 6.8ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:517` |
| 0.0% | 9.3ms | 0.0% | 3.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:877` |
| 0.0% | 9.3ms | 0.0% | 0us | `isLiveStep` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1888` |
| 0.0% | 9.3ms | 0.0% | 0us | `isWorkNarration` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5013` |
| 0.0% | 9.2ms | 0.0% | 0us | `answeringPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1357` |
| 0.0% | 9.2ms | 0.0% | 9.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9919` |
| 0.0% | 9.1ms | 0.0% | 9.1ms | `unwrap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:231` |
| 0.0% | 9.1ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:728` |
| 0.0% | 9.1ms | 0.0% | 0us | `toolDiffs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:31` |
| 0.0% | 9.1ms | 0.0% | 9.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:609` |
| 0.0% | 9.1ms | 0.0% | 9.1ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:562` |
| 0.0% | 9.1ms | 0.0% | 9.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11021` |
| 0.0% | 9.1ms | 0.0% | 3.4ms | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:846` |
| 0.0% | 9.1ms | 0.0% | 3.5ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:502` |
| 0.0% | 9.0ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1540` |
| 0.0% | 9.0ms | 0.0% | 1.2ms | `appendThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:318` |
| 0.0% | 8.9ms | 0.0% | 0us | `livesUnderHeader` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4165` |
| 0.0% | 8.9ms | 0.0% | 8.9ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:201` |
| 0.0% | 8.9ms | 0.0% | 4.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11964` |
| 0.0% | 8.9ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9909` |
| 0.0% | 8.9ms | 0.0% | 6.4ms | `withRetry` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3716` |
| 0.0% | 8.9ms | 0.0% | 6.9ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:211` |
| 0.0% | 8.8ms | 0.0% | 0us | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:243` |
| 0.0% | 8.8ms | 0.0% | 5.3ms | `readCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/renderCall.ts:52` |
| 0.0% | 8.8ms | 0.0% | 0us | `renderCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/renderCall.ts:45` |
| 0.0% | 8.7ms | 0.0% | 7.5ms | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:140` |
| 0.0% | 8.7ms | 0.0% | 7.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11975` |
| 0.0% | 8.7ms | 0.0% | 0us | `think` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:283` |
| 0.0% | 8.7ms | 0.0% | 4.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11950` |
| 0.0% | 8.6ms | 0.0% | 8.6ms | `isSubagentGroup` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentRows.ts:107` |
| 0.0% | 8.6ms | 0.0% | 8.6ms | `sameIds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:483` |
| 0.0% | 8.5ms | 0.0% | 8.5ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:510` |
| 0.0% | 8.4ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10729` |
| 0.0% | 8.4ms | 0.0% | 2.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10739` |
| 0.0% | 8.3ms | 0.0% | 8.3ms | `isLiveLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1881` |
| 0.0% | 8.3ms | 0.0% | 8.3ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 8.3ms | 0.0% | 4.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12007` |
| 0.0% | 8.3ms | 0.0% | 6.2ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11706` |
| 0.0% | 8.3ms | 0.0% | 1.0ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4873` |
| 0.0% | 8.3ms | 0.0% | 8.3ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 8.3ms | 0.0% | 8.3ms | `chatThread` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:8791` |
| 0.0% | 8.2ms | 0.0% | 8.2ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowChanges.ts:30` |
| 0.0% | 8.2ms | 0.0% | 6.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12014` |
| 0.0% | 8.2ms | 0.0% | 8.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:634` |
| 0.0% | 8.2ms | 0.0% | 7.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10989` |
| 0.0% | 8.1ms | 0.0% | 0us | `think` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4560` |
| 0.0% | 8.1ms | 0.0% | 6.1ms | `takeChangedProgress` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:91` |
| 0.0% | 8.1ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4438` |
| 0.0% | 8.1ms | 0.0% | 5.9ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:689` |
| 0.0% | 8.0ms | 0.0% | 8.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2270` |
| 0.0% | 8.0ms | 0.0% | 8.0ms | `turnTotals` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11284` |
| 0.0% | 8.0ms | 0.0% | 2.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11979` |
| 0.0% | 8.0ms | 0.0% | 2.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2613` |
| 0.0% | 7.9ms | 0.0% | 7.9ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1544` |
| 0.0% | 7.9ms | 0.0% | 7.9ms | `MessagePlacement` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts` |
| 0.0% | 7.9ms | 0.0% | 7.9ms | `chunked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:47` |
| 0.0% | 7.9ms | 0.0% | 7.9ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:426` |
| 0.0% | 7.9ms | 0.0% | 5.5ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2867` |
| 0.0% | 7.9ms | 0.0% | 4.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11956` |
| 0.0% | 7.8ms | 0.0% | 7.8ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 7.8ms | 0.0% | 7.8ms | `landSteer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11434` |
| 0.0% | 7.8ms | 0.0% | 2.1ms | `withoutWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:171` |
| 0.0% | 7.8ms | 0.0% | 2.2ms | `appendLaneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:596` |
| 0.0% | 7.7ms | 0.0% | 1.2ms | `isReceivedLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2148` |
| 0.0% | 7.7ms | 0.0% | 0us | `isAgentPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2154` |
| 0.0% | 7.7ms | 0.0% | 0us | `say` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:321` |
| 0.0% | 7.7ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/runningTray.ts:619` |
| 0.0% | 7.7ms | 0.0% | 2.2ms | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1903` |
| 0.0% | 7.6ms | 0.0% | 7.6ms | `publish` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowUpdates.ts:22` |
| 0.0% | 7.6ms | 0.0% | 0us | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:928` |
| 0.0% | 7.6ms | 0.0% | 7.6ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11699` |
| 0.0% | 7.6ms | 0.0% | 3.5ms | `unsentTaken` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:13269` |
| 0.0% | 7.6ms | 0.0% | 7.6ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11971` |
| 0.0% | 7.6ms | 0.0% | 7.6ms | `isAgentPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2158` |
| 0.0% | 7.6ms | 0.0% | 920us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2362` |
| 0.0% | 7.6ms | 0.0% | 7.6ms | `turnHeaderId` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4170` |
| 0.0% | 7.6ms | 0.0% | 7.6ms | `max` | `[native code]` |
| 0.0% | 7.6ms | 0.0% | 7.6ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4404` |
| 0.0% | 7.5ms | 0.0% | 7.5ms | `latestRunSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4906` |
| 0.0% | 7.5ms | 0.0% | 7.5ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:120` |
| 0.0% | 7.5ms | 0.0% | 0us | `rowEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2948` |
| 0.0% | 7.4ms | 0.0% | 7.4ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4423` |
| 0.0% | 7.4ms | 0.0% | 7.4ms | `isIncomingRunLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2867` |
| 0.0% | 7.4ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2637` |
| 0.0% | 7.3ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2488` |
| 0.0% | 7.3ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9959` |
| 0.0% | 7.3ms | 0.0% | 3.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12016` |
| 0.0% | 7.2ms | 0.0% | 0us | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2022` |
| 0.0% | 7.2ms | 0.0% | 7.2ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 7.2ms | 0.0% | 7.2ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:45` |
| 0.0% | 7.2ms | 0.0% | 7.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4328` |
| 0.0% | 7.2ms | 0.0% | 6.0ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:148` |
| 0.0% | 7.2ms | 0.0% | 4.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5018` |
| 0.0% | 7.1ms | 0.0% | 7.1ms | `markPullRequestActivityVersion` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:434` |
| 0.0% | 7.1ms | 0.0% | 0us | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:929` |
| 0.0% | 7.1ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1458` |
| 0.0% | 7.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10772` |
| 0.0% | 7.0ms | 0.0% | 7.0ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1404` |
| 0.0% | 7.0ms | 0.0% | 0us | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11172` |
| 0.0% | 7.0ms | 0.0% | 7.0ms | `lastWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:147` |
| 0.0% | 7.0ms | 0.0% | 7.0ms | `hiddenInBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 7.0ms | 0.0% | 7.0ms | `Map` | `[native code]` |
| 0.0% | 7.0ms | 0.0% | 7.0ms | `markPullRequestCommandVersion` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:437` |
| 0.0% | 7.0ms | 0.0% | 0us | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:930` |
| 0.0% | 6.9ms | 0.0% | 3.2ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:149` |
| 0.0% | 6.9ms | 0.0% | 6.9ms | `stopSeesTurnOpen` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9370` |
| 0.0% | 6.9ms | 0.0% | 0us | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:242` |
| 0.0% | 6.9ms | 0.0% | 6.9ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:115` |
| 0.0% | 6.8ms | 0.0% | 6.8ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:349` |
| 0.0% | 6.8ms | 0.0% | 6.8ms | `finish` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:45` |
| 0.0% | 6.8ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2693` |
| 0.0% | 6.8ms | 0.0% | 0us | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:39` |
| 0.0% | 6.8ms | 0.0% | 6.8ms | `/(?<![\w/.:#-])([\w-][\w.-]*)\/([\w.-]+)#(\d+)\b/g` | `[native code]` |
| 0.0% | 6.8ms | 0.0% | 0us | `foldSegments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1958` |
| 0.0% | 6.8ms | 0.0% | 6.8ms | `delete` | `[native code]` |
| 0.0% | 6.8ms | 0.0% | 2.2ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:199` |
| 0.0% | 6.7ms | 0.0% | 3.4ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3016` |
| 0.0% | 6.7ms | 0.0% | 6.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:21` |
| 0.0% | 6.7ms | 0.0% | 6.7ms | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:129` |
| 0.0% | 6.7ms | 0.0% | 6.7ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:292` |
| 0.0% | 6.7ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1787` |
| 0.0% | 6.7ms | 0.0% | 4.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11966` |
| 0.0% | 6.7ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1406` |
| 0.0% | 6.7ms | 0.0% | 6.7ms | `namedIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:879` |
| 0.0% | 6.7ms | 0.0% | 6.7ms | `drawnTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3650` |
| 0.0% | 6.6ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2901` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2925` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `fromEntries` | `[native code]` |
| 0.0% | 6.6ms | 0.0% | 0us | `takeChangedProgress` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:90` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `rowMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:242` |
| 0.0% | 6.5ms | 0.0% | 3.6ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2935` |
| 0.0% | 6.5ms | 0.0% | 3.6ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11999` |
| 0.0% | 6.5ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1488` |
| 0.0% | 6.5ms | 0.0% | 6.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:601` |
| 0.0% | 6.5ms | 0.0% | 6.5ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:56` |
| 0.0% | 6.5ms | 0.0% | 6.5ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 6.5ms | 0.0% | 0us | `isLineRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2866` |
| 0.0% | 6.5ms | 0.0% | 5.5ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2546` |
| 0.0% | 6.5ms | 0.0% | 3.2ms | `wallSpan` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:166` |
| 0.0% | 6.4ms | 0.0% | 6.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11023` |
| 0.0% | 6.4ms | 0.0% | 6.4ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1647` |
| 0.0% | 6.4ms | 0.0% | 6.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11934` |
| 0.0% | 6.4ms | 0.0% | 6.4ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:289` |
| 0.0% | 6.4ms | 0.0% | 2.9ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12030` |
| 0.0% | 6.3ms | 0.0% | 2.2ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:301` |
| 0.0% | 6.3ms | 0.0% | 6.3ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:267` |
| 0.0% | 6.3ms | 0.0% | 6.3ms | `isWorkNarration` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5006` |
| 0.0% | 6.3ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2767` |
| 0.0% | 6.3ms | 0.0% | 2.1ms | `shownAgentNames` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1997` |
| 0.0% | 6.2ms | 0.0% | 6.2ms | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:115` |
| 0.0% | 6.2ms | 0.0% | 6.2ms | `matchAll` | `[native code]` |
| 0.0% | 6.2ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2472` |
| 0.0% | 6.2ms | 0.0% | 0us | `liveShellLabel` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4726` |
| 0.0% | 6.2ms | 0.0% | 2.0ms | `textFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:288` |
| 0.0% | 6.1ms | 0.0% | 5.2ms | `isWorkNarration` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5007` |
| 0.0% | 6.1ms | 0.0% | 3.6ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:207` |
| 0.0% | 5.9ms | 0.0% | 2.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11993` |
| 0.0% | 5.9ms | 0.0% | 5.9ms | `views` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:917` |
| 0.0% | 5.9ms | 0.0% | 924us | `earlierRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4831` |
| 0.0% | 5.9ms | 0.0% | 3.5ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2549` |
| 0.0% | 5.8ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2496` |
| 0.0% | 5.8ms | 0.0% | 0us | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:857` |
| 0.0% | 5.8ms | 0.0% | 4.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10682` |
| 0.0% | 5.8ms | 0.0% | 5.8ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2291` |
| 0.0% | 5.8ms | 0.0% | 5.8ms | `/&&\|\\|\\|\|\$\(\|[;\n&\|()]\|(?:(?:\\[^\s]\|(?!\$\()[^\s;&\|()]))+/g` | `[native code]` |
| 0.0% | 5.8ms | 0.0% | 0us | `rowEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2949` |
| 0.0% | 5.8ms | 0.0% | 0us | `repliesInFold` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1919` |
| 0.0% | 5.8ms | 0.0% | 2.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10995` |
| 0.0% | 5.7ms | 0.0% | 5.7ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:255` |
| 0.0% | 5.7ms | 0.0% | 0us | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:859` |
| 0.0% | 5.7ms | 0.0% | 5.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:505` |
| 0.0% | 5.7ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10700` |
| 0.0% | 5.7ms | 0.0% | 5.7ms | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:332` |
| 0.0% | 5.7ms | 0.0% | 3.6ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11998` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `now` | `[native code]` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11022` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `hiddenInBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts:202` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12002` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:27` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3480` |
| 0.0% | 5.6ms | 0.0% | 3.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10874` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `chatThread` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1619` |
| 0.0% | 5.6ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:727` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `clearTimeout` | `[native code]` |
| 0.0% | 5.6ms | 0.0% | 3.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2724` |
| 0.0% | 5.6ms | 0.0% | 3.4ms | `keepsOwnRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4648` |
| 0.0% | 5.5ms | 0.0% | 1.2ms | `retryTargetAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:351` |
| 0.0% | 5.5ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:795` |
| 0.0% | 5.5ms | 0.0% | 2.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10347` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `views` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:975` |
| 0.0% | 5.5ms | 0.0% | 4.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10776` |
| 0.0% | 5.5ms | 0.0% | 2.1ms | `incomingPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:352` |
| 0.0% | 5.5ms | 0.0% | 3.3ms | `ownSteerIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4015` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `isEditTool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:358` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:360` |
| 0.0% | 5.5ms | 0.0% | 4.3ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:387` |
| 0.0% | 5.5ms | 0.0% | 3.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:871` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `opensBackgroundTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2003` |
| 0.0% | 5.4ms | 0.0% | 3.1ms | `foldBackgroundTurns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts:180` |
| 0.0% | 5.4ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1452` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3360` |
| 0.0% | 5.4ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9958` |
| 0.0% | 5.4ms | 0.0% | 4.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:132` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:466` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `liveLineFrame` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:123` |
| 0.0% | 5.4ms | 0.0% | 0us | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4300` |
| 0.0% | 5.4ms | 0.0% | 4.4ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:518` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1516` |
| 0.0% | 5.4ms | 0.0% | 1.1ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4337` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4430` |
| 0.0% | 5.3ms | 0.0% | 4.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2606` |
| 0.0% | 5.2ms | 0.0% | 5.2ms | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 5.2ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2694` |
| 0.0% | 5.2ms | 0.0% | 1.1ms | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4633` |
| 0.0% | 5.2ms | 0.0% | 0us | `toolEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:503` |
| 0.0% | 5.2ms | 0.0% | 1.1ms | `rowEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2947` |
| 0.0% | 5.1ms | 0.0% | 4.1ms | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:127` |
| 0.0% | 5.1ms | 0.0% | 5.1ms | `shapedLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3641` |
| 0.0% | 5.1ms | 0.0% | 5.1ms | `earlierRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 5.1ms | 0.0% | 4.0ms | `withTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:66` |
| 0.0% | 5.1ms | 0.0% | 5.1ms | `bareWorked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 5.0ms | 0.0% | 5.0ms | `keys` | `[native code]` |
| 0.0% | 5.0ms | 0.0% | 5.0ms | `shellCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:9` |
| 0.0% | 5.0ms | 0.0% | 5.0ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:299` |
| 0.0% | 5.0ms | 0.0% | 0us | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:558` |
| 0.0% | 5.0ms | 0.0% | 5.0ms | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:116` |
| 0.0% | 5.0ms | 0.0% | 5.0ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:348` |
| 0.0% | 4.9ms | 0.0% | 941us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10480` |
| 0.0% | 4.9ms | 0.0% | 3.7ms | `test` | `[native code]` |
| 0.0% | 4.9ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10288` |
| 0.0% | 4.9ms | 0.0% | 0us | `foldSegments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1967` |
| 0.0% | 4.9ms | 0.0% | 3.7ms | `exec` | `[native code]` |
| 0.0% | 4.8ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2663` |
| 0.0% | 4.8ms | 0.0% | 4.8ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:519` |
| 0.0% | 4.8ms | 0.0% | 0us | `isWorkNarration` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5009` |
| 0.0% | 4.8ms | 0.0% | 1.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11965` |
| 0.0% | 4.7ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1973` |
| 0.0% | 4.7ms | 0.0% | 4.7ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1105` |
| 0.0% | 4.7ms | 0.0% | 4.7ms | `keepsReplyRoom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2738` |
| 0.0% | 4.7ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10492` |
| 0.0% | 4.6ms | 0.0% | 2.3ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11151` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2879` |
| 0.0% | 4.6ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9950` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowChanges.ts:32` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts` |
| 0.0% | 4.6ms | 0.0% | 3.5ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3641` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `headsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1938` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `markTranscriptSummaryVersion` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:440` |
| 0.0% | 4.6ms | 0.0% | 0us | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:931` |
| 0.0% | 4.6ms | 0.0% | 3.3ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:319` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts` |
| 0.0% | 4.6ms | 0.0% | 2.3ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:322` |
| 0.0% | 4.5ms | 0.0% | 1.1ms | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4997` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:196` |
| 0.0% | 4.5ms | 0.0% | 967us | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:352` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `cachedToolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `cachedToolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:359` |
| 0.0% | 4.5ms | 0.0% | 2.4ms | `gridLength` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:5` |
| 0.0% | 4.5ms | 0.0% | 1.1ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3789` |
| 0.0% | 4.5ms | 0.0% | 0us | `umbrellaSteers` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5202` |
| 0.0% | 4.5ms | 0.0% | 0us | `steeredLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4059` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `base` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:133` |
| 0.0% | 4.5ms | 0.0% | 0us | `unwrap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:156` |
| 0.0% | 4.5ms | 0.0% | 0us | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3544` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:112` |
| 0.0% | 4.4ms | 0.0% | 2.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4319` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `views` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:916` |
| 0.0% | 4.4ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2919` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:425` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `startedTasks` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/taskLines.ts:18` |
| 0.0% | 4.4ms | 0.0% | 0us | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4196` |
| 0.0% | 4.4ms | 0.0% | 0us | `showsTimestamp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/timestamps.ts:31` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `wokenUnderFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1963` |
| 0.0% | 4.4ms | 0.0% | 3.3ms | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:42` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `visibleToolItems` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:23` |
| 0.0% | 4.3ms | 0.0% | 3.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:963` |
| 0.0% | 4.3ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2468` |
| 0.0% | 4.3ms | 0.0% | 3.2ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:309` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `rowMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 4.3ms | 0.0% | 924us | `lineCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4694` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:288` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4927` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:142` |
| 0.0% | 4.3ms | 0.0% | 1.1ms | `landSteer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11435` |
| 0.0% | 4.3ms | 0.0% | 948us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11986` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `get` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/shared/rowMemo.ts:28` |
| 0.0% | 4.3ms | 0.0% | 925us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10061` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `noticeOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:66` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:243` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `clear` | `[native code]` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:603` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `tailGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 4.3ms | 0.0% | 3.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10944` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `serialOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowChanges.ts:17` |
| 0.0% | 4.3ms | 0.0% | 0us | `withoutDrafts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3583` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `isRetryablePrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 4.3ms | 0.0% | 943us | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:133` |
| 0.0% | 4.3ms | 0.0% | 2.3ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4346` |
| 0.0% | 4.2ms | 0.0% | 3.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2577` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `staysOut` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3440` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10350` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `/(?:edit\|write\|patch\|replace\|notebookedit)/` | `[native code]` |
| 0.0% | 4.2ms | 0.0% | 0us | `withoutHatEnds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:157` |
| 0.0% | 4.2ms | 0.0% | 0us | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:166` |
| 0.0% | 4.2ms | 0.0% | 3.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10836` |
| 0.0% | 4.2ms | 0.0% | 0us | `foldSegments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1946` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `toolDiffs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 4.2ms | 0.0% | 2.0ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:204` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2543` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:128` |
| 0.0% | 4.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10577` |
| 0.0% | 4.1ms | 0.0% | 2.9ms | `split` | `[native code]` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1461` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/runningTray.ts` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `turnTotals` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11262` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `foldSegments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1947` |
| 0.0% | 4.0ms | 0.0% | 1.8ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2929` |
| 0.0% | 4.0ms | 0.0% | 4.0ms | `staysOut` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 4.0ms | 0.0% | 4.0ms | `keptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 0.0% | 4.0ms | 0.0% | 4.0ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:208` |
| 0.0% | 4.0ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3361` |
| 0.0% | 3.8ms | 0.0% | 3.8ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:305` |
| 0.0% | 3.7ms | 0.0% | 3.7ms | `noteChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:465` |
| 0.0% | 3.7ms | 0.0% | 3.7ms | `holdEdit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 3.7ms | 0.0% | 3.7ms | `endAssistantSegment` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 3.7ms | 0.0% | 3.7ms | `headsOwnTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 3.7ms | 0.0% | 3.7ms | `isWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts` |
| 0.0% | 3.7ms | 0.0% | 0us | `liveWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3848` |
| 0.0% | 3.7ms | 0.0% | 3.7ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:267` |
| 0.0% | 3.7ms | 0.0% | 3.7ms | `backgroundEnds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4990` |
| 0.0% | 3.6ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10889` |
| 0.0% | 3.6ms | 0.0% | 0us | `liveStepGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:91` |
| 0.0% | 3.6ms | 0.0% | 0us | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:380` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `ownsSlot` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:384` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10969` |
| 0.0% | 3.6ms | 0.0% | 0us | `turnArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1379` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10958` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1398` |
| 0.0% | 3.5ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10476` |
| 0.0% | 3.5ms | 0.0% | 0us | `replay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:2214` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10890` |
| 0.0% | 3.5ms | 0.0% | 1.2ms | `imagesFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:307` |
| 0.0% | 3.5ms | 0.0% | 1.1ms | `githubConnectNeed` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/githubConnect.ts:186` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4938` |
| 0.0% | 3.5ms | 0.0% | 1.0ms | `livesUnderHeader` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4148` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1011` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:428` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11733` |
| 0.0% | 3.5ms | 0.0% | 1.2ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:615` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `/(?:^\|[_./:\s])(?:html_)?render(?:\s*\([^)]*\))?$/i` | `[native code]` |
| 0.0% | 3.4ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12001` |
| 0.0% | 3.4ms | 0.0% | 0us | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:249` |
| 0.0% | 3.4ms | 0.0% | 1.0ms | `turnChangedFiles` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:372` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10943` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `compactPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4454` |
| 0.0% | 3.4ms | 0.0% | 1.1ms | `headsOwnTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4459` |
| 0.0% | 3.4ms | 0.0% | 0us | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3963` |
| 0.0% | 3.4ms | 0.0% | 1.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1496` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `firstDateUnchanged` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 3.4ms | 0.0% | 0us | `footerEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2954` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | ````/\?\|```\|~~~\|\n\s*\n\|^\s*(?:[-*+]\|\d+[.)])\s\|\]\(\|https?:\/\//m```` | `[native code]` |
| 0.0% | 3.4ms | 0.0% | 2.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4206` |
| 0.0% | 3.4ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1402` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `spanTimes` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:84` |
| 0.0% | 3.4ms | 0.0% | 2.1ms | `stopRunning` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:827` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1389` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 3.4ms | 0.0% | 1.0ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:432` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `unwrap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:157` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3012` |
| 0.0% | 3.3ms | 0.0% | 2.1ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:909` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2992` |
| 0.0% | 3.3ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2519` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `shellCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:7` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `/(^\|[ \t;&\|])#.*$/gm` | `[native code]` |
| 0.0% | 3.3ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10941` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `commandSaid` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/commandActions.ts:1283` |
| 0.0% | 3.3ms | 0.0% | 1.1ms | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:135` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4548` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `harnessIntoStretches` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2185` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:508` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `turnChangedFiles` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:366` |
| 0.0% | 3.3ms | 0.0% | 1.1ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:210` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `/[.!?](?:\s+\|$)/` | `[native code]` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:831` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:393` |
| 0.0% | 3.2ms | 0.0% | 939us | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:18` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3908` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 3.2ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:284` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4935` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10694` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10891` |
| 0.0% | 3.2ms | 0.0% | 2.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:954` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `steeredAsk` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2039` |
| 0.0% | 3.2ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10479` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2282` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `turnFoldStyle` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts` |
| 0.0% | 3.2ms | 0.0% | 0us | `harnessIntoStretches` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2196` |
| 0.0% | 3.2ms | 0.0% | 2.2ms | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/scripts/measure/chat-sim-step-cost.ts:21` |
| 0.0% | 3.2ms | 0.0% | 2.0ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowChanges.ts:29` |
| 0.0% | 3.2ms | 0.0% | 2.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11960` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 3.2ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10765` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3991` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `noteChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:469` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `repliesIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2067` |
| 0.0% | 3.2ms | 0.0% | 0us | `turnArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1377` |
| 0.0% | 3.1ms | 0.0% | 1.9ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11748` |
| 0.0% | 3.1ms | 0.0% | 2.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2887` |
| 0.0% | 3.1ms | 0.0% | 0us | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4256` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `translatorFor` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/i18n.ts:165` |
| 0.0% | 3.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10966` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:559` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `textFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2494` |
| 0.0% | 3.1ms | 0.0% | 1.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12021` |
| 0.0% | 3.1ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:325` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11154` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3788` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `rowGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:288` |
| 0.0% | 3.1ms | 0.0% | 0us | `workedHeadGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:274` |
| 0.0% | 3.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10714` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `cliHost` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:295` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:999` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10974` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `githubConnectNeed` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/githubConnect.ts:184` |
| 0.0% | 3.0ms | 0.0% | 0us | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:178` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `/^(?:(?:let me\|i['\u2019]ll\|i will) (?:check\|read\|look\|inspect\|search\|run\|test\|review\|verify\|wait)\|(?:i['\u2019]m \|i am )?(?:checking\|reading\|looking\|inspecting\|searching\|running\|testing\|reviewing\|verifying\|waiting))\b/i` | `[native code]` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `turnStopCause` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 3.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9961` |
| 0.0% | 3.0ms | 0.0% | 1.0ms | `turnArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1378` |
| 0.0% | 3.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10282` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `lastWalkthrough` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/walkthroughModel.ts:156` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `harnessIntoStretches` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 3.0ms | 0.0% | 0us | `provenanceNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:197` |
| 0.0% | 3.0ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2930` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4414` |
| 0.0% | 3.0ms | 0.0% | 921us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12019` |
| 0.0% | 3.0ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2436` |
| 0.0% | 2.9ms | 0.0% | 2.9ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1610` |
| 0.0% | 2.9ms | 0.0% | 0us | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:858` |
| 0.0% | 2.9ms | 0.0% | 948us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9925` |
| 0.0% | 2.9ms | 0.0% | 2.9ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:177` |
| 0.0% | 2.9ms | 0.0% | 960us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:841` |
| 0.0% | 2.8ms | 0.0% | 2.8ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1144` |
| 0.0% | 2.8ms | 0.0% | 2.8ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:504` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `deref` | `[native code]` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `drawsNothing` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:30` |
| 0.0% | 2.5ms | 0.0% | 0us | `incomingPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:364` |
| 0.0% | 2.5ms | 0.0% | 0us | `withoutRelayLabelOfMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/relayEnvelope.ts:98` |
| 0.0% | 2.5ms | 0.0% | 0us | `afterHead` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/relayEnvelope.ts:69` |
| 0.0% | 2.5ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1528` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `runningCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.5ms | 0.0% | 1.2ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11768` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4361` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:953` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3900` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:365` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `has` | `[native code]` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2419` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 2.4ms | 0.0% | 1.3ms | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:102` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11766` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `keepsOwnRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10434` |
| 0.0% | 2.3ms | 0.0% | 0us | `agentSigned` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:958` |
| 0.0% | 2.3ms | 0.0% | 0us | `namedFirst` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:911` |
| 0.0% | 2.3ms | 0.0% | 0us | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:616` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:621` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `steerDialogueIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5063` |
| 0.0% | 2.3ms | 0.0% | 1.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12034` |
| 0.0% | 2.3ms | 0.0% | 0us | `steerDialogueIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5066` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `toolEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:505` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `clearPlanScope` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/planScopeDriftStore.ts:75` |
| 0.0% | 2.3ms | 0.0% | 1.2ms | `next` | `[native code]` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1403` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `openFolds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.3ms | 0.0% | 0us | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:345` |
| 0.0% | 2.3ms | 0.0% | 0us | `workedHeadGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:265` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `workedHeadGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:261` |
| 0.0% | 2.3ms | 0.0% | 0us | `answerAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1799` |
| 0.0% | 2.3ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2722` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:205` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `mergeThoughts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/thoughts.ts:39` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `editsCard` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3382` |
| 0.0% | 2.3ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10535` |
| 0.0% | 2.3ms | 0.0% | 1.3ms | `noteNotRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:127` |
| 0.0% | 2.3ms | 0.0% | 0us | `tool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:478` |
| 0.0% | 2.2ms | 0.0% | 1.1ms | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4641` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `citeBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9479` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `renderedBody` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `idleCompactingLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `endedTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `recordedPromptParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/inlinePrompt.ts:181` |
| 0.0% | 2.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10367` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:936` |
| 0.0% | 2.2ms | 0.0% | 1.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2610` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `hatSaysEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:144` |
| 0.0% | 2.2ms | 0.0% | 1.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4322` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 2.2ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10411` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:982` |
| 0.0% | 2.2ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:260` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3443` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:507` |
| 0.0% | 2.2ms | 0.0% | 925us | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1114` |
| 0.0% | 2.2ms | 0.0% | 1.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2830` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `isBeforeFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2741` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `ownerRecord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:318` |
| 0.0% | 2.2ms | 0.0% | 924us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10813` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `observeWorking` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 2.2ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12018` |
| 0.0% | 2.2ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11894` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10982` |
| 0.0% | 2.2ms | 0.0% | 1.0ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:400` |
| 0.0% | 2.2ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1556` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4632` |
| 0.0% | 2.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10586` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `carryPrompts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11388` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `MessagePlacement` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:18` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `RowSeq` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:31` |
| 0.0% | 2.1ms | 0.0% | 0us | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:58` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:376` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `performIteration` | `[native code]` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `imagesFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:299` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `stopSeesTurnOpen` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:446` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `earlierRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4848` |
| 0.0% | 2.1ms | 0.0% | 902us | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:20` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `promptAuthor` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/multiplayer/participants.ts` |
| 0.0% | 2.1ms | 0.0% | 1.2ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11718` |
| 0.0% | 2.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10737` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:97` |
| 0.0% | 2.1ms | 0.0% | 1.1ms | `reduceLiveState` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9341` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4206` |
| 0.0% | 2.1ms | 0.0% | 1.2ms | `lastWalkthrough` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/walkthroughModel.ts:159` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `lateSteersLast` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1823` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `cutLongRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/runParts.ts` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `afterSends` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4495` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12035` |
| 0.0% | 2.1ms | 0.0% | 1.0ms | `turnChangedFiles` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:397` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 2.1ms | 0.0% | 963us | `promptRoot` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:18140` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `staysOut` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3403` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `dropOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:605` |
| 0.0% | 2.1ms | 0.0% | 0us | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:557` |
| 0.0% | 2.1ms | 0.0% | 0us | `AcpmuxDirectClient` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:2064` |
| 0.0% | 2.1ms | 0.0% | 0us | `replay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:2210` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `stringValue` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:6` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `isAnswer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1781` |
| 0.0% | 2.1ms | 0.0% | 0us | `callDescription` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:218` |
| 0.0% | 2.1ms | 0.0% | 0us | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:194` |
| 0.0% | 2.1ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2434` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `foldedBackgroundIds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10992` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `isTodoToolCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/hiddenTools.ts` |
| 0.0% | 2.1ms | 0.0% | 1.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4195` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `foldTailTurns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3042` |
| 0.0% | 2.1ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3006` |
| 0.0% | 2.1ms | 0.0% | 0us | `sameUsageStats` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/usageStats.ts:86` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.1ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2428` |
| 0.0% | 2.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10478` |
| 0.0% | 2.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10894` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `noteReplace` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 2.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10648` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `storedOverrides` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `settleCompactions` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:353` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `readMember` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:71` |
| 0.0% | 2.0ms | 0.0% | 967us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2717` |
| 0.0% | 2.0ms | 0.0% | 0us | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4330` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:192` |
| 0.0% | 2.0ms | 0.0% | 0us | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:163` |
| 0.0% | 2.0ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2710` |
| 0.0% | 2.0ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11940` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `sessionEntryList` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `/(?<=\s)/` | `[native code]` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `autoResumeAttempt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/autoResumeStatus.ts:15` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `splice` | `[native code]` |
| 0.0% | 2.0ms | 0.0% | 0us | `backgroundEnds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:537` |
| 0.0% | 2.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10665` |
| 0.0% | 2.0ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3362` |
| 0.0% | 2.0ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11029` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `isCompletedPlumbingTool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/hiddenTools.ts` |
| 0.0% | 2.0ms | 0.0% | 0us | `citeBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9475` |
| 0.0% | 2.0ms | 0.0% | 0us | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:193` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `shellCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 2.0ms | 0.0% | 0us | `isEdit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:359` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2714` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:952` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10945` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12038` |
| 0.0% | 2.0ms | 0.0% | 0us | `turnEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:622` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `isAnswer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.0ms | 0.0% | 0us | `out` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2570` |
| 0.0% | 2.0ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2719` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `textFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:284` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:332` |
| 0.0% | 2.0ms | 0.0% | 0us | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2018` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `isEditCard` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2770` |
| 0.0% | 2.0ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2963` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `reduceAgentPair` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentPairs.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10447` |
| 0.0% | 2.0ms | 0.0% | 1.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11918` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `isLiveStep` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `withoutAssignments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:139` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11162` |
| 0.0% | 1.9ms | 0.0% | 0us | `(anonymous)` | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/index.js:6` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `promptRecorded` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/handedBack.ts:28` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `(anonymous)` | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/cjs/react.development.js:1000` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `readMember` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts` |
| 0.0% | 1.9ms | 0.0% | 0us | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/transcriptDisclosureModel.ts:420` |
| 0.0% | 1.9ms | 0.0% | 965us | `sendingTo` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4703` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `translatorFor` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/i18n.ts` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `foldedWithoutWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11035` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2522` |
| 0.0% | 1.9ms | 0.0% | 0us | `carryOpenCalls` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9577` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1609` |
| 0.0% | 1.9ms | 0.0% | 1.0ms | `lastWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:153` |
| 0.0% | 1.9ms | 0.0% | 950us | `noticeBody` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:217` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:551` |
| 0.0% | 1.9ms | 0.0% | 0us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11771` |
| 0.0% | 1.9ms | 0.0% | 0us | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/permissions/cardHeight.ts:29` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `step` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/permissions/cardHeight.ts` |
| 0.0% | 1.9ms | 0.0% | 963us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10876` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `mix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3340` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `imagesFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:298` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1463` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `rowMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:239` |
| 0.0% | 1.9ms | 0.0% | 0us | `tool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:475` |
| 0.0% | 1.8ms | 0.0% | 1.8ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:181` |
| 0.0% | 1.8ms | 0.0% | 1.8ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3978` |
| 0.0% | 1.7ms | 0.0% | 1.7ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:259` |
| 0.0% | 1.7ms | 0.0% | 1.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11994` |
| 0.0% | 1.6ms | 0.0% | 1.6ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:264` |
| 0.0% | 1.5ms | 0.0% | 1.5ms | `awaitsPermission` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/toolGroups.ts` |
| 0.0% | 1.4ms | 0.0% | 1.4ms | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:525` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `namedIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `sentByPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:518` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:333` |
| 0.0% | 1.3ms | 0.0% | 0us | `unsentTaken` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:13270` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `incomingContext` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5009` |
| 0.0% | 1.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10348` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:133` |
| 0.0% | 1.2ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:800` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `closeBatch` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11871` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isBeforeFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2740` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `values` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4972` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `/^\d+$/` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `lastWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:149` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:171` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `publishedSubagentViews` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:15991` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4246` |
| 0.0% | 1.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10354` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `offerResult` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:59` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isReply` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `/^[A-Za-z_]\w*=/` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1620` |
| 0.0% | 1.2ms | 0.0% | 0us | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:255` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `harnessIntoStretches` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2187` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `endsTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:877` |
| 0.0% | 1.2ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2933` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `footerEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2960` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:139` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `sessionUpdate` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/records.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2989` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `subsessionCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/subsessionCalls.ts` |
| 0.0% | 1.2ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:647` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `endsDrawingRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 1.2ms | 0.0% | 0us | `endedBackgroundTurns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3261` |
| 0.0% | 1.2ms | 0.0% | 0us | `openBackgroundsBefore` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:175` |
| 0.0% | 1.2ms | 0.0% | 0us | `openBefore` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/backgroundSpans.ts:73` |
| 0.0% | 1.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10279` |
| 0.0% | 1.2ms | 0.0% | 0us | `promptEndsBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:1913` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `lastWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:152` |
| 0.0% | 1.2ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1405` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3350` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `openBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:270` |
| 0.0% | 1.2ms | 0.0% | 0us | `nextSeq` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:942` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `agentKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/shared/agentKey.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isLiveThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.2ms | 0.0% | 0us | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2023` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowChanges.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4873` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `carryOpenCalls` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9576` |
| 0.0% | 1.2ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1566` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:281` |
| 0.0% | 1.2ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1411` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `out` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `get` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/shared/rowMemo.ts:25` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `publishedSubagentViews` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10576` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `inOrder` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:560` |
| 0.0% | 1.2ms | 0.0% | 0us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11769` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `fromAgent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:327` |
| 0.0% | 1.2ms | 0.0% | 0us | `noticeOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:81` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `/(?:^\|\s)\u00B7\s*turn\s+\d+\s*,\s*[\w -]+(?::[^\n]*)?$/i` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 0us | `laneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/laneReport.ts:318` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `settingArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/hostSettings.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `visit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:41` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `appendThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 1.2ms | 0.0% | 0us | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:47` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `keptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:87` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:99` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1969` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3937` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3716` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:448` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:152` |
| 0.0% | 1.2ms | 0.0% | 0us | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1113` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `prompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:148` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:701` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `/^\[([^\]\n]{1,64})\]\s+(\S[\s\S]*)$/` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4571` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4211` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `tailMidTurnShown` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:8710` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `earlierRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4829` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `withTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:67` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4371` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `resultTokenSplit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/tokenSplit.ts:83` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `backgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11182` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2666` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isRetryContinuation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/retryState.ts:189` |
| 0.0% | 1.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10371` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:5` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11170` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `/^[A-Za-z_]\w*=$/` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `personCameIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3458` |
| 0.0% | 1.1ms | 0.0% | 0us | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3528` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3336` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `settingsAskCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/githubConnect.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `cachedToolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:356` |
| 0.0% | 1.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10976` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `/~resume-\d+$/` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2723` |
| 0.0% | 1.1ms | 0.0% | 0us | `replay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:2215` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `replyFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `namedIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:870` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `liveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3602` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `withSender` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:389` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10491` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:254` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:9` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `think` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1115` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `githubConnectCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/githubConnect.ts:149` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:253` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `flatIntoArray` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2908` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4629` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `clearPlanScope` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/planScopeDriftStore.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `sentSteer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4463` |
| 0.0% | 1.1ms | 0.0% | 0us | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4312` |
| 0.0% | 1.1ms | 0.0% | 0us | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3527` |
| 0.0% | 1.1ms | 0.0% | 0us | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:581` |
| 0.0% | 1.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10283` |
| 0.0% | 1.1ms | 0.0% | 0us | `prompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:136` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:377` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isCacheCompaction` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/cacheCompaction.ts:13` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `markAgentProgressSource` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:103` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4575` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `notedLiveShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3673` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:981` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `end` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:379` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2932` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `fromAgent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` |
| 0.0% | 1.1ms | 0.0% | 0us | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:39` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isEmptyFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 0us | `bareWorked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5303` |
| 0.0% | 1.1ms | 0.0% | 0us | `toolDiffs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:32` |
| 0.0% | 1.1ms | 0.0% | 0us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11767` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `end` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:380` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `afterSends` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4496` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `resultTokenSplit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/tokenSplit.ts:77` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2310` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `resultTokenSplit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/tokenSplit.ts:75` |
| 0.0% | 1.1ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:15142` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `HoverPrefetch` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/hoverPrefetch.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10059` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `steerDialogueIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5067` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `footerAfter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10808` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `usageStatsOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/usageStats.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10877` |
| 0.0% | 1.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10355` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3914` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `tool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:473` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `lineCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4678` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `backgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11187` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:195` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9901` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `incomingContext` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:8734` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3348` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11903` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10959` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:589` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4930` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:374` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `steeredAsk` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:145` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `citeBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9470` |
| 0.0% | 1.1ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2695` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `mixVersion` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isTerminal` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1473` |
| 0.0% | 1.1ms | 0.0% | 0us | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:432` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `senderRecord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/senderIdentity.ts` |
| 0.0% | 1.1ms | 0.0% | 0us | `withSender` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:391` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `trimPreparedRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4860` |
| 0.0% | 1.1ms | 0.0% | 0us | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4437` |
| 0.0% | 1.1ms | 0.0% | 0us | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:556` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `noteChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:462` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `promptRecorded` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/handedBack.ts:30` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `taskOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:144` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `drawn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:167` |
| 0.0% | 1.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10430` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4951` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10275` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `spanTimes` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:83` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `min` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `lineCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4679` |
| 0.0% | 1.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10752` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `deferLateSteers` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isFailed` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:222` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1146` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `memberKind` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:101` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:175` |
| 0.0% | 1.0ms | 0.0% | 0us | `memberOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:171` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1416` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isPlumbingCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/hiddenTools.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `visit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:300` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `memberOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `provenanceNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:201` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isEdit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `lateSteersLast` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1835` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `landSteer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `followWindow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/i18n.ts:69` |
| 0.0% | 1.0ms | 0.0% | 0us | `currentLanguage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/i18n.ts:79` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:424` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `id` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:618` |
| 0.0% | 1.0ms | 0.0% | 0us | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:630` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `openFolds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1305` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2667` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `steeredLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:839` |
| 0.0% | 1.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10349` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `/\s+/` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isWorkedLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2014` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `/(?<!\S)(?:--body(?:-file)?\|--title\|-b\|-t)(?:=\|\s+)((?:\\[\s\S]\|"(?:[^"\\]\|\\.)*"\|'[^']*'\|[^\s\\;&\|()"'])+)/g` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4864` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `answeredInChat` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11765` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:165` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9938` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:132` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:454` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:324` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `readMcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:66` |
| 0.0% | 1.0ms | 0.0% | 0us | `tool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:488` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1977` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceLiveState` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `stuckAttention` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/loopEpisode.ts:35` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10565` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `endedTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3206` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `liveCompaction` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4417` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4552` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `namedIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:873` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `promptRecorded` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/handedBack.ts:27` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:106` |
| 0.0% | 1.0ms | 0.0% | 0us | `toolEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:500` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:154` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4433` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `suggestionFenced` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10286` |
| 0.0% | 1.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10529` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `stoppingOpens` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `fromAgent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:328` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:8` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:170` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `keptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:100` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2720` |
| 0.0% | 1.0ms | 0.0% | 0us | `keepsReplyRoom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2735` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11892` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isMuseTodoCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/hiddenTools.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `started` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:127` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `think` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4564` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2961` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `liveCompaction` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:970` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `turnTotals` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11279` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11153` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10719` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:323` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10066` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:275` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/thoughts.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10750` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10508` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2699` |
| 0.0% | 1.0ms | 0.0% | 0us | `turnArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1376` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:342` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10671` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:146` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `hasTimestamp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/timestamps.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `noteChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:467` |
| 0.0% | 1.0ms | 0.0% | 0us | `headsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1942` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isOwnTurnLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1947` |
| 0.0% | 1.0ms | 0.0% | 0us | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4325` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `startsWith` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:788` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `wallSpan` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:165` |
| 0.0% | 1.0ms | 0.0% | 0us | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:355` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `changedFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3345` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `answeringPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1349` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `inputIsFresh` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/tokenSplit.ts:55` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10477` |
| 0.0% | 1.0ms | 0.0% | 0us | `resultTokenSplit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/tokenSplit.ts:80` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isFailed` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2928` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `statusEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2808` |
| 0.0% | 1.0ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3014` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `splitsFold` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1904` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isTurnPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:883` |
| 0.0% | 1.0ms | 0.0% | 0us | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:250` |
| 0.0% | 1.0ms | 0.0% | 0us | `startsFold` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1914` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `trim` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:153` |
| 0.0% | 999us | 0.0% | 999us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2397` |
| 0.0% | 998us | 0.0% | 998us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11747` |
| 0.0% | 998us | 0.0% | 998us | `receivedAgentMessages` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2218` |
| 0.0% | 997us | 0.0% | 997us | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4208` |
| 0.0% | 997us | 0.0% | 997us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11901` |
| 0.0% | 995us | 0.0% | 995us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11983` |
| 0.0% | 995us | 0.0% | 995us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:641` |
| 0.0% | 993us | 0.0% | 993us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2479` |
| 0.0% | 992us | 0.0% | 992us | `topsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1910` |
| 0.0% | 992us | 0.0% | 0us | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1905` |
| 0.0% | 992us | 0.0% | 992us | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:138` |
| 0.0% | 992us | 0.0% | 992us | `transcriptGapScale` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/chatDisplay.ts:909` |
| 0.0% | 992us | 0.0% | 992us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:767` |
| 0.0% | 990us | 0.0% | 990us | `answeringPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1356` |
| 0.0% | 990us | 0.0% | 990us | `autoResumeAttempt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/autoResumeStatus.ts:8` |
| 0.0% | 989us | 0.0% | 0us | `(anonymous)` | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/cjs/react.development.js:1283` |
| 0.0% | 989us | 0.0% | 989us | `(anonymous)` | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/cjs/react.development.js:609` |
| 0.0% | 989us | 0.0% | 989us | `isContinuationFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2939` |
| 0.0% | 989us | 0.0% | 0us | `footerEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2956` |
| 0.0% | 989us | 0.0% | 989us | `withSubagentLines` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/runningTray.ts:449` |
| 0.0% | 988us | 0.0% | 0us | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:348` |
| 0.0% | 988us | 0.0% | 988us | `footerWorkingGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:308` |
| 0.0% | 988us | 0.0% | 988us | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:36` |
| 0.0% | 987us | 0.0% | 987us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2461` |
| 0.0% | 986us | 0.0% | 0us | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4376` |
| 0.0% | 986us | 0.0% | 986us | `foregroundAgents` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4605` |
| 0.0% | 985us | 0.0% | 985us | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:345` |
| 0.0% | 984us | 0.0% | 984us | `join` | `[native code]` |
| 0.0% | 984us | 0.0% | 984us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:833` |
| 0.0% | 983us | 0.0% | 983us | `usageStatsOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/usageStats.ts:57` |
| 0.0% | 983us | 0.0% | 983us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2290` |
| 0.0% | 983us | 0.0% | 983us | `isStepRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 982us | 0.0% | 982us | `tool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:489` |
| 0.0% | 982us | 0.0% | 0us | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:856` |
| 0.0% | 982us | 0.0% | 0us | `background` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:521` |
| 0.0% | 982us | 0.0% | 982us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 981us | 0.0% | 981us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3009` |
| 0.0% | 981us | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10601` |
| 0.0% | 981us | 0.0% | 981us | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 980us | 0.0% | 980us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2934` |
| 0.0% | 978us | 0.0% | 978us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10343` |
| 0.0% | 976us | 0.0% | 976us | `tailGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:393` |
| 0.0% | 975us | 0.0% | 975us | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 975us | 0.0% | 975us | `sentByChief` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 975us | 0.0% | 975us | `compactionOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:32` |
| 0.0% | 975us | 0.0% | 0us | `nativeBefore` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:17307` |
| 0.0% | 975us | 0.0% | 975us | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:41` |
| 0.0% | 975us | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11071` |
| 0.0% | 975us | 0.0% | 975us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11037` |
| 0.0% | 975us | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12029` |
| 0.0% | 973us | 0.0% | 973us | `citeBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9480` |
| 0.0% | 972us | 0.0% | 972us | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1600` |
| 0.0% | 970us | 0.0% | 970us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9577` |
| 0.0% | 970us | 0.0% | 970us | `isBeforeFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 969us | 0.0% | 0us | `tool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:483` |
| 0.0% | 969us | 0.0% | 969us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:864` |
| 0.0% | 967us | 0.0% | 967us | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:320` |
| 0.0% | 965us | 0.0% | 965us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2988` |
| 0.0% | 965us | 0.0% | 965us | `startsSession` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 964us | 0.0% | 964us | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/composerStatusModel.ts:162` |
| 0.0% | 964us | 0.0% | 0us | `readComposerStatus` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/composerStatusModel.ts:203` |
| 0.0% | 963us | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10531` |
| 0.0% | 960us | 0.0% | 960us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5014` |
| 0.0% | 955us | 0.0% | 955us | `replySegment` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/records.ts` |
| 0.0% | 955us | 0.0% | 955us | `shownNoticeBody` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:74` |
| 0.0% | 955us | 0.0% | 0us | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2020` |
| 0.0% | 955us | 0.0% | 0us | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:563` |
| 0.0% | 955us | 0.0% | 955us | `foldsAsWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2168` |
| 0.0% | 954us | 0.0% | 954us | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3351` |
| 0.0% | 954us | 0.0% | 954us | `pullRequestRowKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:453` |
| 0.0% | 952us | 0.0% | 952us | `prompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:135` |
| 0.0% | 950us | 0.0% | 950us | `reduceLiveState` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9073` |
| 0.0% | 948us | 0.0% | 948us | `visit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts` |
| 0.0% | 948us | 0.0% | 948us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10712` |
| 0.0% | 945us | 0.0% | 945us | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:25` |
| 0.0% | 942us | 0.0% | 942us | `cliHost` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` |
| 0.0% | 940us | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1998` |
| 0.0% | 937us | 0.0% | 937us | `liveWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3849` |
| 0.0% | 935us | 0.0% | 935us | `execWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts` |
| 0.0% | 934us | 0.0% | 934us | `commandsFromUpdate` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/slashCommands.ts` |
| 0.0% | 933us | 0.0% | 933us | `liveModes` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/permissionModes.ts` |
| 0.0% | 933us | 0.0% | 0us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11774` |
| 0.0% | 933us | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11088` |
| 0.0% | 932us | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:287` |
| 0.0% | 932us | 0.0% | 0us | `provenanceNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:182` |
| 0.0% | 932us | 0.0% | 932us | `line` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:154` |
| 0.0% | 931us | 0.0% | 931us | `endedBackgroundTurns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3260` |
| 0.0% | 929us | 0.0% | 929us | `footerEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 928us | 0.0% | 928us | `reduceLiveState` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9114` |
| 0.0% | 928us | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:719` |
| 0.0% | 928us | 0.0% | 928us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10450` |
| 0.0% | 927us | 0.0% | 927us | `startedTasks` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/taskLines.ts:20` |
| 0.0% | 926us | 0.0% | 926us | `replace` | `[native code]` |
| 0.0% | 926us | 0.0% | 0us | `(module)` | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/marked/lib/marked.esm.js:14` |
| 0.0% | 926us | 0.0% | 0us | `replace` | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/marked/lib/marked.esm.js:13` |
| 0.0% | 924us | 0.0% | 924us | `runningCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4655` |
| 0.0% | 924us | 0.0% | 924us | `foldedRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:171` |
| 0.0% | 924us | 0.0% | 0us | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:285` |
| 0.0% | 923us | 0.0% | 923us | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:96` |
| 0.0% | 921us | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:359` |
| 0.0% | 920us | 0.0% | 920us | `harnessWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:67` |
| 0.0% | 919us | 0.0% | 0us | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3347` |
| 0.0% | 918us | 0.0% | 918us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10679` |
| 0.0% | 918us | 0.0% | 918us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12045` |
| 0.0% | 918us | 0.0% | 918us | `isStopped` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 917us | 0.0% | 0us | `steeredLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4060` |
| 0.0% | 917us | 0.0% | 917us | `ownSteerIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 916us | 0.0% | 916us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 915us | 0.0% | 915us | `showsTimestamp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/timestamps.ts` |
| 0.0% | 914us | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4839` |
| 0.0% | 912us | 0.0% | 912us | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts` |
| 0.0% | 910us | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1446` |
| 0.0% | 910us | 0.0% | 910us | `hidesContinuedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 908us | 0.0% | 0us | `turnEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:623` |
| 0.0% | 905us | 0.0% | 905us | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4351` |
| 0.0% | 904us | 0.0% | 904us | `toolWalkthrough` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/walkthroughModel.ts:141` |
| 0.0% | 904us | 0.0% | 904us | `mcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:56` |
| 0.0% | 900us | 0.0% | 900us | `citeBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9472` |
| 0.0% | 899us | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10278` |
| 0.0% | 899us | 0.0% | 899us | `bgDoneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/bgDoneNotice.ts` |
| 0.0% | 897us | 0.0% | 897us | `footerEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2958` |
| 0.0% | 897us | 0.0% | 897us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3369` |
| 0.0% | 896us | 0.0% | 896us | `/\.{3,}\|\u2026/g` | `[native code]` |
| 0.0% | 895us | 0.0% | 895us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10880` |
| 0.0% | 881us | 0.0% | 881us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2927` |

## Function Details

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:913` | Self: 10.9% (1.96s) | Total: 10.9% (1.96s) | Samples: 1765

**Called by:**
- `emitNow` (1765)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:956` | Self: 9.0% (1.63s) | Total: 9.1% (1.64s) | Samples: 1443

**Called by:**
- `advance` (1449)

**Calls:**
- `push` (6)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:720` | Self: 6.3% (1.14s) | Total: 6.4% (1.16s) | Samples: 1026

**Called by:**
- `advance` (1041)

**Calls:**
- `slice` (15)

### `slice`
`[native code]` | Self: 5.7% (1.04s) | Total: 5.7% (1.04s) | Samples: 909

**Called by:**
- `turnViewFrom` (465)
- `turnViewFrom` (145)
- `turnViewFrom` (136)
- `turnViewFrom` (123)
- `retainVisibleReplies` (16)
- `turnViewFrom` (15)
- `read` (5)
- `isPullRequestCommand` (1)
- `lex` (1)
- `turnViewFrom` (1)
- `provenanceNotice` (1)

### `freshLayoutArrays`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4070` | Self: 3.6% (653.3ms) | Total: 3.6% (653.3ms) | Samples: 564

**Called by:**
- `layoutConversation` (564)

### `set`
`[native code]` | Self: 3.5% (642.8ms) | Total: 3.5% (642.8ms) | Samples: 574

**Called by:**
- `copyLayoutRows` (197)
- `copyLayoutRows` (180)
- `copyLayoutRows` (168)
- `copyLayoutRows` (27)
- `reduceEvent` (1)
- `set` (1)

### `freshLayoutArrays`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4072` | Self: 3.5% (640.5ms) | Total: 3.5% (640.5ms) | Samples: 572

**Called by:**
- `layoutConversation` (572)

### `freshLayoutArrays`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4073` | Self: 3.3% (596.8ms) | Total: 3.3% (596.8ms) | Samples: 534

**Called by:**
- `layoutConversation` (534)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:839` | Self: 2.5% (451.6ms) | Total: 2.5% (463.7ms) | Samples: 407

**Called by:**
- `advance` (418)

**Calls:**
- `showsTimestamp` (6)
- `showsTimestamp` (4)
- `showsTimestamp` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:791` | Self: 2.3% (432.2ms) | Total: 2.4% (433.2ms) | Samples: 381

**Called by:**
- `advance` (382)

**Calls:**
- `push` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:958` | Self: 2.1% (388.0ms) | Total: 2.1% (391.3ms) | Samples: 348

**Called by:**
- `advance` (351)

**Calls:**
- `push` (2)
- `copyDataProperties` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:793` | Self: 1.9% (342.9ms) | Total: 1.9% (342.9ms) | Samples: 308

**Called by:**
- `advance` (308)

### `copyDataProperties`
`[native code]` | Self: 1.5% (277.2ms) | Total: 1.5% (277.2ms) | Samples: 250

**Called by:**
- `shapeLiveRows` (19)
- `layoutConversation` (13)
- `reduceEvent` (10)
- `emitNow` (9)
- `turnViewFrom` (9)
- `emitNow` (8)
- `appendThought` (7)
- `emitNow` (6)
- `emitNow` (6)
- `emitNow` (5)
- `layoutConversation` (4)
- `mergeToolItem` (4)
- `emitNow` (4)
- `layoutConversation` (4)
- `emitNow` (4)
- `emitNow` (4)
- `emitNow` (4)
- `emitNow` (4)
- `emitNow` (4)
- `emitNow` (4)
- `emitNow` (4)
- `mergeToolItem` (3)
- `emitNow` (3)
- `emitNow` (3)
- `shapeTurn` (3)
- `emitNow` (3)
- `(anonymous)` (3)
- `reduceEvent` (3)
- `emitNow` (3)
- `reduceEvent` (3)
- `appendThought` (3)
- `emitNow` (3)
- `update` (3)
- `emitNow` (3)
- `emitNow` (3)
- `emitNow` (3)
- `shapeTurn` (3)
- `emitNow` (3)
- `mergeToolItem` (2)
- `mergeToolItem` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `shapeTurn` (2)
- `reduceEvent` (2)
- `reduceEvent` (2)
- `shapeTurn` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `mergeToolItem` (2)
- `emitNow` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `emitNow` (2)
- `reduceEvent` (2)
- `shapeTurn` (1)
- `emitNow` (1)
- `tool` (1)
- `shapeTurn` (1)
- `publishedSummary` (1)
- `emitNow` (1)
- `emitNow` (1)
- `turnViewFrom` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `reduceEvent` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `tool` (1)
- `publishedSummary` (1)
- `publishedSummary` (1)
- `shapeTurn` (1)
- `backgroundTask` (1)
- `turnViewFrom` (1)
- `shapeTurn` (1)
- `(anonymous)` (1)
- `publishedSummary` (1)
- `publishedSummary` (1)
- `publishedSummary` (1)

### `subarray`
`[native code]` | Self: 1.4% (261.6ms) | Total: 1.4% (261.6ms) | Samples: 237

**Called by:**
- `copyLayoutRows` (76)
- `copyLayoutRows` (58)
- `copyLayoutRows` (54)
- `copyLayoutRows` (49)

### `(program)`
`/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/index.js:1` | Self: 1.2% (224.0ms) | Total: 1.2% (224.0ms) | Samples: 1

### `filter`
`[native code]` | Self: 0.9% (173.0ms) | Total: 1.7% (321.5ms) | Samples: 154

**Called by:**
- `shapeLiveTurn` (45)
- `toolFindings` (35)
- `visibleToolItems` (29)
- `shapeTurn` (18)
- `read` (18)
- `shapeTurn` (17)
- `shapedTurn` (16)
- `reduceEvent` (16)
- `steps` (11)
- `shapedTurn` (9)
- `toolDiffs` (8)
- `turnViewFrom` (7)
- `liveClock` (6)
- `shapedTurn` (6)
- `shapeTurn` (6)
- `turnCopyParts` (6)
- `(anonymous)` (4)
- `isWorkNarration` (4)
- `foldSegments` (4)
- `turnViewFrom` (4)
- `withoutDrafts` (4)
- `harnessIntoStretches` (3)
- `landSteer` (3)
- `replay` (3)
- `toolFindings` (2)
- `shapeTurn` (1)
- `openBefore` (1)

**Calls:**
- `(anonymous)` (39)
- `(anonymous)` (33)
- `(anonymous)` (15)
- `(anonymous)` (14)
- `(anonymous)` (6)
- `(anonymous)` (6)
- `(anonymous)` (5)
- `(anonymous)` (3)
- `(anonymous)` (2)
- `(anonymous)` (2)
- `isEdit` (2)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `some` (1)
- `(anonymous)` (1)
- `isEdit` (1)

### `with`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:54` | Self: 0.9% (168.3ms) | Total: 0.9% (168.3ms) | Samples: 150

**Called by:**
- `nextSeq` (150)

### `freshLayoutArrays`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4071` | Self: 0.6% (120.6ms) | Total: 0.6% (120.6ms) | Samples: 109

**Called by:**
- `layoutConversation` (109)

### `rowEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2946` | Self: 0.4% (87.4ms) | Total: 0.7% (132.7ms) | Samples: 78

**Called by:**
- `layoutConversation` (69)
- `layoutConversation` (42)
- `layoutConversation` (7)

**Calls:**
- `statusEdge` (27)
- `statusEdge` (12)
- `statusEdge` (1)

### `Set`
`[native code]` | Self: 0.4% (80.4ms) | Total: 0.4% (80.4ms) | Samples: 36

**Called by:**
- `retainVisibleReplies` (33)
- `retainVisibleReplies` (2)
- `resolveLanguage` (1)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:94` | Self: 0.4% (76.5ms) | Total: 0.4% (76.5ms) | Samples: 70

**Called by:**
- `livesUnderHeader` (13)
- `claudeInPlace` (12)
- `turnViewFrom` (6)
- `shapeTurn` (6)
- `shapeTurn` (5)
- `turnViewFrom` (5)
- `foldBackgroundRuns` (4)
- `foldsInOrder` (4)
- `offersShown` (4)
- `umbrellaSteers` (3)
- `shapeLiveRows` (3)
- `turnArms` (2)
- `turnArms` (2)
- `turnArms` (1)

### `some`
`[native code]` | Self: 0.3% (70.3ms) | Total: 1.0% (180.7ms) | Samples: 63

**Called by:**
- `keepsRow` (39)
- `reduceEvent` (23)
- `turnViewFrom` (15)
- `repliesIn` (10)
- `retainVisibleReplies` (8)
- `liveWait` (6)
- `liveFoldHidesWork` (6)
- `foldSegments` (5)
- `withoutWrapUp` (5)
- `supersededFooters` (4)
- `withoutHatEnds` (4)
- `shape` (3)
- `shapeLiveTurn` (3)
- `liveFoldHidesWork` (3)
- `reduceEvent` (2)
- `foldBackgroundTurns` (2)
- `out` (2)
- `livesUnderHeader` (2)
- `shapedTurn` (2)
- `isEdit` (2)
- `turnWork` (2)
- `answerAt` (2)
- `reduceEvent` (2)
- `shapeTurn` (2)
- `shapeTurn` (1)
- `startsSession` (1)
- `turnViewFrom` (1)
- `filter` (1)
- `reduceEvent` (1)
- `(anonymous)` (1)
- `liveFoldHidesWork` (1)
- `shapeTurn` (1)

**Calls:**
- `(anonymous)` (30)
- `(anonymous)` (24)
- `(anonymous)` (9)
- `(anonymous)` (8)
- `(anonymous)` (6)
- `(anonymous)` (6)
- `repliesInFold` (5)
- `(anonymous)` (3)
- `hatSaysEnd` (2)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `shows` (1)
- `drawn` (1)

### `withTail`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:69` | Self: 0.3% (69.5ms) | Total: 0.3% (69.5ms) | Samples: 61

**Called by:**
- `nextSeq` (61)

### `rowGridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` | Self: 0.3% (67.1ms) | Total: 0.3% (67.1ms) | Samples: 57

**Called by:**
- `gridMark` (57)

### `messageRunFoldLook`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:240` | Self: 0.3% (66.0ms) | Total: 0.3% (66.0ms) | Samples: 58

**Called by:**
- `foldMessageRuns` (58)

### `find`
`[native code]` | Self: 0.3% (65.1ms) | Total: 0.5% (98.0ms) | Samples: 60

**Called by:**
- `agentKey` (50)
- `lex` (22)
- `shapeTurn` (7)
- `shapeTurn` (3)
- `withRetry` (2)
- `gridLength` (2)
- `carryOpenCalls` (2)
- `emitNow` (2)
- `reduceEvent` (1)

**Calls:**
- `(anonymous)` (25)
- `(anonymous)` (1)
- `startsWith` (1)
- `isFinalAnswer` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)

### `hasTimestamp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/timestamps.ts:20` | Self: 0.3% (60.2ms) | Total: 0.5% (96.4ms) | Samples: 54

**Called by:**
- `dated` (52)
- `showsTimestamp` (28)
- `showsTimestamp` (4)
- `turnClock` (2)

**Calls:**
- `Date` (32)

### `compactionRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:622` | Self: 0.3% (59.0ms) | Total: 0.3% (59.0ms) | Samples: 53

**Called by:**
- `settleCompactions` (46)
- `reduceEvent` (6)
- `reduceEvent` (1)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:347` | Self: 0.3% (58.9ms) | Total: 21.0% (3.79s) | Samples: 50

**Called by:**
- `(module)` (3366)

**Calls:**
- `layoutConversation` (2616)
- `layoutConversation` (209)
- `layoutConversation` (96)
- `layoutConversation` (63)
- `layoutConversation` (37)
- `layoutConversation` (35)
- `layoutConversation` (34)
- `layoutConversation` (30)
- `layoutConversation` (29)
- `layoutConversation` (26)
- `layoutConversation` (25)
- `layoutConversation` (16)
- `layoutConversation` (15)
- `layoutConversation` (12)
- `layoutConversation` (10)
- `layoutConversation` (9)
- `layoutConversation` (7)
- `layoutConversation` (7)
- `layoutConversation` (7)
- `layoutConversation` (6)
- `layoutConversation` (5)
- `layoutConversation` (4)
- `layoutConversation` (3)
- `layoutConversation` (3)
- `layoutConversation` (3)
- `layoutConversation` (2)
- `layoutConversation` (2)
- `layoutConversation` (1)
- `layoutConversation` (1)
- `layoutConversation` (1)
- `layoutConversation` (1)
- `layoutConversation` (1)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:549` | Self: 0.2% (53.7ms) | Total: 0.2% (53.7ms) | Samples: 48

**Called by:**
- `reduceEvent` (26)
- `reduceEvent` (21)
- `reduceEvent` (1)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:212` | Self: 0.2% (51.5ms) | Total: 0.5% (96.5ms) | Samples: 47

**Called by:**
- `turnViewFrom` (40)
- `withSubagentLines` (40)

**Calls:**
- `filter` (18)
- `WeakRef` (10)
- `slice` (5)

### `notedLiveShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3670` | Self: 0.2% (51.0ms) | Total: 6.0% (1.08s) | Samples: 46

**Called by:**
- `shapedTurn` (971)

**Calls:**
- `liveTurn` (671)
- `shapeTurn` (46)
- `shapeTurn` (35)
- `shapeTurn` (19)
- `shapeTurn` (15)
- `shapeTurn` (11)
- `shapeTurn` (9)
- `withRetry` (8)
- `shapeTurn` (7)
- `shapeTurn` (6)
- `shapeTurn` (6)
- `shapeTurn` (5)
- `shapeTurn` (4)
- `shapeTurn` (4)
- `shapeTurn` (4)
- `shapeTurn` (4)
- `shapeTurn` (4)
- `(anonymous)` (4)
- `shapeTurn` (4)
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
- `(anonymous)` (2)
- `shapeTurn` (2)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `liveTurn` (1)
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

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.2% (49.7ms) | Total: 0.2% (49.7ms) | Samples: 45

**Called by:**
- `some` (30)
- `filter` (5)
- `findIndex` (4)
- `notedLiveShape` (2)
- `flatIntoArrayWithCallback` (2)
- `every` (2)

### `compactionRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:623` | Self: 0.2% (48.0ms) | Total: 0.2% (48.0ms) | Samples: 44

**Called by:**
- `settleCompactions` (33)
- `reduceEvent` (11)

### `isBareAgentText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:22` | Self: 0.2% (44.7ms) | Total: 0.2% (53.9ms) | Samples: 40

**Called by:**
- `isVisiblyEmptyMessage` (47)
- `isVisiblyEmptyMessage` (1)

**Calls:**
- `isVisiblyEmptyText` (8)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1549` | Self: 0.2% (41.2ms) | Total: 0.2% (41.2ms) | Samples: 37

**Called by:**
- `turnViewFrom` (37)

### `rowMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:230` | Self: 0.2% (39.2ms) | Total: 0.2% (39.2ms) | Samples: 36

**Called by:**
- `gridMark` (32)
- `noticeUnderFooter` (4)

### `steadyRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1606` | Self: 0.2% (38.1ms) | Total: 0.2% (38.1ms) | Samples: 36

**Called by:**
- `shapedTurn` (36)

### `assign`
`[native code]` | Self: 0.2% (37.4ms) | Total: 0.2% (37.4ms) | Samples: 33

**Called by:**
- `codexLiveTurn` (21)
- `codexLiveTurn` (11)
- `shapeLiveRows` (1)

### `noteKeptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:47` | Self: 0.2% (37.3ms) | Total: 0.2% (37.3ms) | Samples: 31

**Called by:**
- `sorted` (31)

### `Date`
`[native code]` | Self: 0.2% (36.1ms) | Total: 0.2% (36.1ms) | Samples: 32

**Called by:**
- `hasTimestamp` (32)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1442` | Self: 0.1% (35.2ms) | Total: 0.1% (35.2ms) | Samples: 31

**Called by:**
- `turnViewFrom` (31)

### `pageShown`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:18150` | Self: 0.1% (35.0ms) | Total: 0.1% (36.0ms) | Samples: 33

**Called by:**
- `emit` (34)

**Calls:**
- `reduceEvent` (1)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` | Self: 0.1% (34.3ms) | Total: 0.1% (34.3ms) | Samples: 30

**Called by:**
- `withSubagentLines` (24)
- `turnViewFrom` (6)

### `parse`
`[native code]` | Self: 0.1% (32.9ms) | Total: 0.1% (32.9ms) | Samples: 30

**Called by:**
- `parseJSON` (30)

### `agentKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/shared/agentKey.ts:4` | Self: 0.1% (32.6ms) | Total: 0.4% (87.0ms) | Samples: 30

**Called by:**
- `turnFoldStyle` (80)

**Calls:**
- `find` (50)

### `noteNotRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:128` | Self: 0.1% (32.5ms) | Total: 0.1% (32.5ms) | Samples: 30

**Called by:**
- `reduceRun` (30)

### `turnArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1375` | Self: 0.1% (32.5ms) | Total: 0.4% (78.1ms) | Samples: 29

**Called by:**
- `turnViewFrom` (71)

**Calls:**
- `turnFoldStyle` (35)
- `turnFoldStyle` (5)
- `turnFoldStyle` (2)

### `isVisiblyEmptyText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:10` | Self: 0.1% (32.1ms) | Total: 0.1% (32.1ms) | Samples: 28

**Called by:**
- `isVisiblyEmptyMessage` (13)
- `isBareAgentText` (8)
- `hasMessage` (4)
- `isReply` (3)

### `rowGridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2016` | Self: 0.1% (31.1ms) | Total: 0.1% (32.2ms) | Samples: 28

**Called by:**
- `gridMark` (29)

**Calls:**
- `isWorkedLine` (1)

### `sameShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1648` | Self: 0.1% (30.6ms) | Total: 0.3% (61.2ms) | Samples: 28

**Called by:**
- `steadyRows` (55)
- `sameShape` (1)

**Calls:**
- `sameShape` (22)
- `sameShape` (3)
- `sameShape` (1)
- `sameShape` (1)
- `sameShape` (1)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:560` | Self: 0.1% (30.4ms) | Total: 0.1% (30.4ms) | Samples: 29

**Called by:**
- `reduceEvent` (29)

### `statusEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` | Self: 0.1% (30.3ms) | Total: 0.1% (30.3ms) | Samples: 27

**Called by:**
- `rowEdge` (27)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4350` | Self: 0.1% (29.8ms) | Total: 0.2% (40.6ms) | Samples: 25

**Called by:**
- `advance` (35)

**Calls:**
- `LINE` (10)

### `sameShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1631` | Self: 0.1% (29.3ms) | Total: 0.1% (29.3ms) | Samples: 27

**Called by:**
- `sameShape` (22)
- `steadyRows` (5)

### `note`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowUpdates.ts:19` | Self: 0.1% (28.3ms) | Total: 0.1% (28.3ms) | Samples: 26

**Called by:**
- `set` (26)

### `(anonymous)`
`/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/cjs/react-jsx-runtime.development.js` | Self: 0.1% (28.3ms) | Total: 0.1% (28.3ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `noteKeptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:42` | Self: 0.1% (27.6ms) | Total: 0.1% (27.6ms) | Samples: 25

**Called by:**
- `sorted` (15)
- `turnViewFrom` (10)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:298` | Self: 0.1% (27.0ms) | Total: 0.1% (27.0ms) | Samples: 23

**Called by:**
- `reduceEvent` (22)
- `reduceEvent` (1)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` | Self: 0.1% (26.7ms) | Total: 0.1% (26.7ms) | Samples: 25

**Called by:**
- `set` (25)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:499` | Self: 0.1% (26.2ms) | Total: 0.1% (26.2ms) | Samples: 25

**Called by:**
- `find` (25)

### `gridScale`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:119` | Self: 0.1% (25.4ms) | Total: 0.1% (25.4ms) | Samples: 24

**Called by:**
- `layoutConversation` (24)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:257` | Self: 0.1% (24.8ms) | Total: 0.1% (24.8ms) | Samples: 22

**Called by:**
- `shapedTurn` (18)
- `(anonymous)` (4)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:499` | Self: 0.1% (24.1ms) | Total: 0.1% (24.1ms) | Samples: 22

**Called by:**
- `turnViewFrom` (22)

### `isQuietThought`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/thoughts.ts:28` | Self: 0.1% (24.1ms) | Total: 0.1% (24.1ms) | Samples: 22

**Called by:**
- `latestRunSteps` (9)
- `(anonymous)` (8)
- `every` (5)

### `with`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts` | Self: 0.1% (23.9ms) | Total: 0.1% (23.9ms) | Samples: 21

**Called by:**
- `nextSeq` (21)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4312` | Self: 0.1% (23.4ms) | Total: 0.2% (37.7ms) | Samples: 21

**Called by:**
- `advance` (34)

**Calls:**
- `visit` (12)
- `visit` (1)

### `findIndex`
`[native code]` | Self: 0.1% (22.9ms) | Total: 0.3% (59.7ms) | Samples: 21

**Called by:**
- `shapedTurn` (13)
- `shapeTurn` (11)
- `turnViewFrom` (9)
- `turnClock` (8)
- `reduceEvent` (7)
- `shapedTurn` (1)

**Calls:**
- `(anonymous)` (9)
- `(anonymous)` (9)
- `(anonymous)` (5)
- `(anonymous)` (4)
- `(anonymous)` (1)

### `stringify`
`[native code]` | Self: 0.1% (22.6ms) | Total: 0.1% (22.6ms) | Samples: 20

**Called by:**
- `mergeToolItem` (20)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts` | Self: 0.1% (22.6ms) | Total: 0.1% (22.6ms) | Samples: 20

**Called by:**
- `shapedTurn` (20)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12008` | Self: 0.1% (22.5ms) | Total: 0.1% (24.5ms) | Samples: 20

**Called by:**
- `emit` (22)

**Calls:**
- `copyDataProperties` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11922` | Self: 0.1% (22.3ms) | Total: 0.1% (22.3ms) | Samples: 21

**Called by:**
- `emit` (21)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:311` | Self: 0.1% (22.1ms) | Total: 0.1% (22.1ms) | Samples: 19

**Called by:**
- `(module)` (19)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:334` | Self: 0.1% (22.0ms) | Total: 0.1% (22.0ms) | Samples: 20

**Called by:**
- `reduceEvent` (11)
- `reduceEvent` (3)
- `reduceEvent` (2)
- `reduceEvent` (2)
- `endAssistantSegment` (1)
- `reduceEvent` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4324` | Self: 0.1% (21.9ms) | Total: 0.1% (21.9ms) | Samples: 20

**Called by:**
- `shapeLiveRows` (20)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9917` | Self: 0.1% (21.9ms) | Total: 0.1% (23.2ms) | Samples: 20

**Called by:**
- `reduce` (21)

**Calls:**
- `sessionUpdate` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4413` | Self: 0.1% (21.6ms) | Total: 0.2% (40.3ms) | Samples: 20

**Called by:**
- `advance` (37)

**Calls:**
- `transcriptGap` (5)
- `transcriptGap` (3)
- `workedHeadGap` (3)
- `transcriptGap` (2)
- `transcriptGap` (1)
- `gridLength` (1)
- `transcriptGap` (1)
- `transcriptGap` (1)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/shared/rowMemo.ts:38` | Self: 0.1% (21.3ms) | Total: 0.1% (21.3ms) | Samples: 19

**Called by:**
- `member` (18)
- `shapedTurn` (1)

### `settingArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/hostSettings.ts:62` | Self: 0.1% (21.0ms) | Total: 0.1% (21.0ms) | Samples: 20

**Called by:**
- `experimentArm` (20)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4408` | Self: 0.1% (20.9ms) | Total: 0.1% (20.9ms) | Samples: 18

**Called by:**
- `shapeLiveRows` (18)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:726` | Self: 0.1% (20.9ms) | Total: 1.0% (187.0ms) | Samples: 18

**Called by:**
- `advance` (163)

**Calls:**
- `slice` (145)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2360` | Self: 0.1% (20.9ms) | Total: 0.1% (22.8ms) | Samples: 19

**Called by:**
- `shapedTurn` (21)

**Calls:**
- `isAgentPrompt` (2)

### `readWord`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:530` | Self: 0.1% (20.7ms) | Total: 0.1% (20.7ms) | Samples: 19

**Called by:**
- `lex` (18)
- `lex` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3957` | Self: 0.1% (20.5ms) | Total: 0.1% (24.1ms) | Samples: 19

**Called by:**
- `shapeLiveTurn` (22)

**Calls:**
- `isVisiblyEmptyMessage` (2)
- `assign` (1)

### `isVisiblyEmptyMessage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:31` | Self: 0.1% (20.4ms) | Total: 0.1% (20.4ms) | Samples: 19

**Called by:**
- `shapedTurn` (6)
- `(anonymous)` (4)
- `retainVisibleReplies` (3)
- `(anonymous)` (2)
- `continuationStart` (2)
- `withoutDrafts` (1)
- `(anonymous)` (1)

### `prefixFlatMap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:139` | Self: 0.1% (20.2ms) | Total: 0.1% (20.2ms) | Samples: 18

**Called by:**
- `read` (18)

### `sort`
`[native code]` | Self: 0.1% (20.0ms) | Total: 0.1% (20.0ms) | Samples: 17

**Called by:**
- `liveClock` (14)
- `createSimulation` (2)
- `replay` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4432` | Self: 0.1% (19.5ms) | Total: 0.1% (34.1ms) | Samples: 17

**Called by:**
- `advance` (30)

**Calls:**
- `copyDataProperties` (13)

### `isWorkNarration`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5008` | Self: 0.1% (19.3ms) | Total: 0.1% (22.6ms) | Samples: 17

**Called by:**
- `isTakeaway` (20)

**Calls:**
- `/[.!?](?:\s+\|$)/` (2)
- `split` (1)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:177` | Self: 0.1% (18.9ms) | Total: 0.1% (18.9ms) | Samples: 17

**Called by:**
- `(anonymous)` (17)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1511` | Self: 0.1% (18.9ms) | Total: 0.2% (36.7ms) | Samples: 17

**Called by:**
- `turnViewFrom` (33)

**Calls:**
- `supersededFooters` (5)
- `supersededFooters` (5)
- `supersededFooters` (4)
- `supersededFooters` (1)
- `supersededFooters` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3652` | Self: 0.1% (18.8ms) | Total: 0.9% (175.0ms) | Samples: 16

**Called by:**
- `notedLiveShape` (156)

**Calls:**
- `foldMessageRuns` (41)
- `foldMessageRuns` (37)
- `foldBackgroundRuns` (17)
- `foldBackgroundRuns` (13)
- `foldBackgroundRuns` (9)
- `cutLongRuns` (5)
- `foldMessageRuns` (5)
- `foldMessageRuns` (4)
- `foldBackgroundRuns` (1)
- `foldBackgroundRuns` (1)
- `foldMessageRuns` (1)
- `foldBackgroundRuns` (1)
- `foldBackgroundRuns` (1)
- `foldMessageRuns` (1)
- `foldMessageRuns` (1)
- `foldBackgroundRuns` (1)
- `foldMessageRuns` (1)

### `cloneObject`
`[native code]` | Self: 0.1% (18.8ms) | Total: 0.1% (18.8ms) | Samples: 17

**Called by:**
- `liveFoldHidesWork` (5)
- `appendThought` (4)
- `endAssistantSegment` (3)
- `shapeTurn` (3)
- `reduceLiveState` (1)
- `(anonymous)` (1)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:517` | Self: 0.1% (18.6ms) | Total: 0.1% (18.6ms) | Samples: 17

**Called by:**
- `turnViewFrom` (17)

### `gridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1904` | Self: 0.1% (18.5ms) | Total: 0.2% (39.3ms) | Samples: 17

**Called by:**
- `layoutConversation` (35)

**Calls:**
- `headsIncomingTurn` (13)
- `headsIncomingTurn` (4)
- `headsIncomingTurn` (1)

### `(module)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/scripts/measure/chat-sim-step-cost.ts:23` | Self: 0.1% (18.5ms) | Total: 0.1% (24.3ms) | Samples: 17

**Calls:**
- `now` (4)
- `max` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1460` | Self: 0.1% (18.4ms) | Total: 0.1% (33.4ms) | Samples: 16

**Called by:**
- `turnViewFrom` (29)

**Calls:**
- `isVisiblyEmptyMessage` (6)
- `isVisiblyEmptyMessage` (4)
- `isVisiblyEmptyMessage` (2)
- `isVisiblyEmptyMessage` (1)

### `seekReplay`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.1% (18.4ms) | Total: 0.1% (18.4ms) | Samples: 16

**Called by:**
- `advance` (16)

### `(unknown)`
`[native code]` | Self: 0.1% (18.4ms) | Total: 0.1% (18.4ms) | Samples: 15

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4885` | Self: 0.1% (18.4ms) | Total: 0.1% (27.9ms) | Samples: 16

**Called by:**
- `some` (24)

**Calls:**
- `keepsOwnRow` (5)
- `keepsOwnRow` (2)
- `awaitsPermission` (1)

### `map`
`[native code]` | Self: 0.1% (18.3ms) | Total: 0.2% (36.5ms) | Samples: 17

**Called by:**
- `retainVisibleReplies` (16)
- `textFromContent` (4)
- `foldSegments` (4)
- `shapeTurn` (4)
- `createSimulation` (3)
- `toolDiffs` (1)

**Calls:**
- `(anonymous)` (5)
- `(anonymous)` (4)
- `(anonymous)` (3)
- `(anonymous)` (1)
- `textFromContent` (1)
- `(anonymous)` (1)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:165` | Self: 0.1% (18.0ms) | Total: 0.1% (18.0ms) | Samples: 16

**Called by:**
- `(anonymous)` (9)
- `shapedTurn` (7)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4315` | Self: 0.0% (18.0ms) | Total: 0.0% (18.0ms) | Samples: 16

**Called by:**
- `advance` (16)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9884` | Self: 0.0% (17.7ms) | Total: 0.0% (17.7ms) | Samples: 17

**Called by:**
- `seekReplay` (17)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4403` | Self: 0.0% (17.5ms) | Total: 0.9% (175.2ms) | Samples: 15

**Called by:**
- `shapeLiveRows` (156)

**Calls:**
- `liveClock` (29)
- `liveClock` (22)
- `assign` (21)
- `liveClock` (14)
- `liveClock` (12)
- `liveClock` (12)
- `liveClock` (9)
- `liveClock` (9)
- `liveClock` (7)
- `liveClock` (3)
- `liveClock` (1)
- `liveClock` (1)
- `liveClock` (1)

### `shellCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:8` | Self: 0.0% (17.5ms) | Total: 0.1% (23.3ms) | Samples: 16

**Called by:**
- `pullRequestSourceCommand` (21)

**Calls:**
- `/&&\|\\|\\|\|\$\(\|[;\n&\|()]\|(?:(?:\\[^\s]\|(?!\$\()[^\s;&\|()]))+/g` (5)

### `replyFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:316` | Self: 0.0% (17.3ms) | Total: 0.0% (17.3ms) | Samples: 16

**Called by:**
- `pullRequestRowKey` (16)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts` | Self: 0.0% (17.2ms) | Total: 0.0% (17.2ms) | Samples: 15

**Called by:**
- `turnViewFrom` (8)
- `shapeLiveRows` (3)
- `shapeTurn` (1)
- `turnViewFrom` (1)
- `livesUnderHeader` (1)
- `offersShown` (1)

### `push`
`[native code]` | Self: 0.0% (17.0ms) | Total: 0.0% (17.0ms) | Samples: 16

**Called by:**
- `turnViewFrom` (6)
- `shapeTurn` (3)
- `turnViewFrom` (2)
- `noteChange` (1)
- `lex` (1)
- `shapeTurn` (1)
- `turnCopyParts` (1)
- `turnViewFrom` (1)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:176` | Self: 0.0% (17.0ms) | Total: 0.0% (17.0ms) | Samples: 15

**Called by:**
- `withSubagentLines` (13)
- `turnViewFrom` (2)

### `runParts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/runParts.ts:50` | Self: 0.0% (16.9ms) | Total: 0.0% (16.9ms) | Samples: 15

**Called by:**
- `cutLongRuns` (15)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10783` | Self: 0.0% (16.6ms) | Total: 0.1% (27.0ms) | Samples: 15

**Called by:**
- `reduce` (25)

**Calls:**
- `textFromContent` (6)
- `textFromContent` (2)
- `textFromContent` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11987` | Self: 0.0% (16.4ms) | Total: 0.1% (20.6ms) | Samples: 15

**Called by:**
- `emit` (19)

**Calls:**
- `copyDataProperties` (3)
- `includes` (1)

### `get`
`[native code]` | Self: 0.0% (16.3ms) | Total: 0.0% (16.3ms) | Samples: 14

**Called by:**
- `mcpCall` (8)
- `reduceEvent` (2)
- `reduceEvent` (1)
- `noteKeptPrefix` (1)
- `read` (1)
- `reduceEvent` (1)

### `steeredLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4056` | Self: 0.0% (16.2ms) | Total: 0.2% (40.6ms) | Samples: 14

**Called by:**
- `shapeTurn` (36)

**Calls:**
- `turnFoldStyle` (16)
- `foldsInOrder` (5)
- `turnFoldStyle` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:955` | Self: 0.0% (16.1ms) | Total: 0.0% (16.1ms) | Samples: 14

**Called by:**
- `advance` (14)

### `add`
`[native code]` | Self: 0.0% (15.9ms) | Total: 0.0% (15.9ms) | Samples: 14

**Called by:**
- `retainVisibleReplies` (14)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3787` | Self: 0.0% (15.8ms) | Total: 0.2% (44.3ms) | Samples: 14

**Called by:**
- `filter` (39)

**Calls:**
- `hidesEveryCall` (18)
- `isVisiblyEmptyMessage` (6)
- `isVisiblyEmptyMessage` (1)

### `flatIntoArrayWithCallback`
`[native code]` | Self: 0.0% (15.8ms) | Total: 0.4% (83.0ms) | Samples: 15

**Called by:**
- `flatMap` (52)
- `shapeTurn` (7)
- `flatIntoArrayWithCallback` (6)
- `shapeTurn` (5)
- `shapeTurn` (3)
- `shownAgentNames` (2)
- `earlierRun` (2)
- `shapeTurn` (1)

**Calls:**
- `(anonymous)` (16)
- `withoutDrafts` (9)
- `flatIntoArrayWithCallback` (6)
- `(anonymous)` (6)
- `(anonymous)` (5)
- `(anonymous)` (5)
- `withoutDrafts` (4)
- `(anonymous)` (4)
- `(anonymous)` (2)
- `(anonymous)` (2)
- `flatIntoArray` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)

### `prefixFlatMap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:132` | Self: 0.0% (15.5ms) | Total: 0.0% (17.7ms) | Samples: 14

**Called by:**
- `read` (16)

**Calls:**
- `keptPrefix` (1)
- `keptPrefix` (1)

### `markOneRowChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowChanges.ts:31` | Self: 0.0% (15.5ms) | Total: 0.1% (18.6ms) | Samples: 14

**Called by:**
- `sorted` (17)

**Calls:**
- `serialOf` (3)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:363` | Self: 0.0% (15.4ms) | Total: 0.0% (15.4ms) | Samples: 14

**Called by:**
- `set` (14)

### `putOrder`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:48` | Self: 0.0% (15.3ms) | Total: 0.0% (15.3ms) | Samples: 14

**Called by:**
- `set` (14)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4323` | Self: 0.0% (15.2ms) | Total: 0.6% (109.3ms) | Samples: 13

**Called by:**
- `advance` (96)

**Calls:**
- `rowEdge` (69)
- `rowEdge` (6)
- `rowEdge` (4)
- `rowEdge` (4)

### `headsIncomingTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1935` | Self: 0.0% (15.1ms) | Total: 0.0% (15.1ms) | Samples: 13

**Called by:**
- `gridMark` (13)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:95` | Self: 0.0% (15.0ms) | Total: 0.0% (15.0ms) | Samples: 14

**Called by:**
- `turnViewFrom` (12)
- `foldBackgroundRuns` (1)
- `turnArms` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3972` | Self: 0.0% (15.0ms) | Total: 0.7% (133.4ms) | Samples: 13

**Called by:**
- `shapeLiveTurn` (121)

**Calls:**
- `liveFoldHidesWork` (40)
- `liveFoldHidesWork` (22)
- `liveFoldHidesWork` (20)
- `liveFoldHidesWork` (16)
- `liveFoldHidesWork` (7)
- `liveFoldHidesWork` (1)
- `liveFoldHidesWork` (1)
- `liveFoldHidesWork` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12022` | Self: 0.0% (14.8ms) | Total: 0.0% (14.8ms) | Samples: 13

**Called by:**
- `emit` (13)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11938` | Self: 0.0% (14.7ms) | Total: 0.1% (18.7ms) | Samples: 12

**Called by:**
- `emit` (16)

**Calls:**
- `copyDataProperties` (3)
- `keys` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2290` | Self: 0.0% (14.6ms) | Total: 0.1% (26.4ms) | Samples: 13

**Called by:**
- `shapedTurn` (21)
- `notedLiveShape` (3)

**Calls:**
- `findIndex` (11)

### `noteKeptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:48` | Self: 0.0% (14.4ms) | Total: 0.0% (14.4ms) | Samples: 14

**Called by:**
- `sorted` (12)
- `turnViewFrom` (2)

### `readWord`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:586` | Self: 0.0% (14.3ms) | Total: 0.0% (14.3ms) | Samples: 13

**Called by:**
- `lex` (13)

### `withTail`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts` | Self: 0.0% (14.2ms) | Total: 0.0% (14.2ms) | Samples: 12

**Called by:**
- `nextSeq` (11)
- `nextSeq` (1)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:505` | Self: 0.0% (14.1ms) | Total: 0.3% (68.6ms) | Samples: 13

**Called by:**
- `turnViewFrom` (62)

**Calls:**
- `Set` (33)
- `map` (16)

### `sameShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1645` | Self: 0.0% (14.1ms) | Total: 0.0% (14.1ms) | Samples: 13

**Called by:**
- `steadyRows` (13)

### `statusEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2801` | Self: 0.0% (13.9ms) | Total: 0.0% (13.9ms) | Samples: 12

**Called by:**
- `rowEdge` (12)

### `activityFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:414` | Self: 0.0% (13.8ms) | Total: 0.0% (13.8ms) | Samples: 13

**Called by:**
- `rowFindings` (13)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4294` | Self: 0.0% (13.7ms) | Total: 0.0% (13.7ms) | Samples: 12

**Called by:**
- `shapeLiveRows` (12)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4435` | Self: 0.0% (13.3ms) | Total: 0.0% (17.8ms) | Samples: 11

**Called by:**
- `advance` (15)

**Calls:**
- `copyDataProperties` (4)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4429` | Self: 0.0% (13.1ms) | Total: 0.1% (32.0ms) | Samples: 12

**Called by:**
- `advance` (29)

**Calls:**
- `tailGap` (11)
- `tailGap` (4)
- `tailGap` (1)
- `footerAfter` (1)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:343` | Self: 0.0% (13.1ms) | Total: 0.0% (13.1ms) | Samples: 12

**Called by:**
- `set` (12)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12000` | Self: 0.0% (13.0ms) | Total: 0.0% (17.3ms) | Samples: 12

**Called by:**
- `emit` (16)

**Calls:**
- `copyDataProperties` (4)

### `workKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3352` | Self: 0.0% (13.0ms) | Total: 0.0% (13.0ms) | Samples: 12

**Called by:**
- `shapeTurn` (12)

### `get`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/shared/rowMemo.ts` | Self: 0.0% (12.7ms) | Total: 0.0% (12.7ms) | Samples: 11

**Called by:**
- `member` (11)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10060` | Self: 0.0% (12.6ms) | Total: 0.0% (12.6ms) | Samples: 11

**Called by:**
- `reduce` (11)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11957` | Self: 0.0% (12.6ms) | Total: 0.0% (12.6ms) | Samples: 10

**Called by:**
- `emit` (10)

### `with`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:52` | Self: 0.0% (12.6ms) | Total: 0.0% (12.6ms) | Samples: 11

**Called by:**
- `nextSeq` (11)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:774` | Self: 0.0% (12.6ms) | Total: 0.1% (27.6ms) | Samples: 11

**Called by:**
- `advance` (24)

**Calls:**
- `experimentArm` (8)
- `experimentArm` (5)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12017` | Self: 0.0% (12.5ms) | Total: 0.1% (18.6ms) | Samples: 11

**Called by:**
- `emit` (17)

**Calls:**
- `copyDataProperties` (6)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11955` | Self: 0.0% (12.5ms) | Total: 0.1% (19.0ms) | Samples: 11

**Called by:**
- `emit` (17)

**Calls:**
- `copyDataProperties` (6)

### `liveGapLook`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:75` | Self: 0.0% (12.4ms) | Total: 0.0% (12.4ms) | Samples: 11

**Called by:**
- `tailGap` (11)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1484` | Self: 0.0% (12.4ms) | Total: 10.0% (1.81s) | Samples: 11

**Called by:**
- `turnViewFrom` (1628)

**Calls:**
- `notedLiveShape` (971)
- `notedLiveShape` (156)
- `shapeTurn` (50)
- `shapeTurn` (39)
- `shapeTurn` (34)
- `shapeTurn` (21)
- `shapeTurn` (21)
- `shapeTurn` (17)
- `shapeTurn` (17)
- `shapeTurn` (16)
- `shapeTurn` (16)
- `shapeTurn` (15)
- `shapeTurn` (15)
- `shapeTurn` (13)
- `shapeTurn` (12)
- `shapeTurn` (11)
- `shapeTurn` (11)
- `shapeTurn` (9)
- `shapeTurn` (8)
- `shapeTurn` (7)
- `shapeTurn` (7)
- `shapeTurn` (6)
- `shapeTurn` (6)
- `shapeTurn` (6)
- `shapeTurn` (6)
- `shapeTurn` (6)
- `shapeTurn` (6)
- `shapedLiveTurn` (5)
- `shapeTurn` (5)
- `shapeTurn` (5)
- `shapeTurn` (5)
- `shapeTurn` (5)
- `shapeTurn` (4)
- `shapeTurn` (4)
- `shapeTurn` (4)
- `shapeTurn` (4)
- `shapeTurn` (4)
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
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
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
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:191` | Self: 0.0% (12.3ms) | Total: 0.0% (12.3ms) | Samples: 11

**Called by:**
- `withSubagentLines` (11)

### `emit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11619` | Self: 0.0% (12.3ms) | Total: 0.0% (12.3ms) | Samples: 11

**Called by:**
- `seekReplay` (11)

### `isPullRequestCommand`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:144` | Self: 0.0% (12.2ms) | Total: 0.0% (14.3ms) | Samples: 11

**Called by:**
- `(anonymous)` (13)

**Calls:**
- `/\s+/` (1)
- `split` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10984` | Self: 0.0% (12.2ms) | Total: 0.0% (12.2ms) | Samples: 5

**Called by:**
- `reduce` (5)

### `sameShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1644` | Self: 0.0% (12.1ms) | Total: 0.0% (12.1ms) | Samples: 11

**Called by:**
- `steadyRows` (10)
- `sameShape` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:948` | Self: 0.0% (12.1ms) | Total: 0.1% (28.2ms) | Samples: 11

**Called by:**
- `advance` (26)

**Calls:**
- `some` (15)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11882` | Self: 0.0% (12.0ms) | Total: 0.0% (17.6ms) | Samples: 11

**Called by:**
- `emit` (16)

**Calls:**
- `clearTimeout` (5)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:300` | Self: 0.0% (12.0ms) | Total: 0.0% (12.0ms) | Samples: 11

**Called by:**
- `(module)` (11)

### `compound`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:128` | Self: 0.0% (11.9ms) | Total: 0.0% (12.9ms) | Samples: 11

**Called by:**
- `list` (12)

**Calls:**
- `join` (1)

### `settleNextSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1166` | Self: 0.0% (11.9ms) | Total: 0.0% (11.9ms) | Samples: 11

**Called by:**
- `turnViewFrom` (11)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3945` | Self: 0.0% (11.8ms) | Total: 2.0% (370.4ms) | Samples: 10

**Called by:**
- `shapeLiveTurn` (330)

**Calls:**
- `codexLiveTurn` (156)
- `shapeAs` (46)
- `codexLiveTurn` (20)
- `codexLiveTurn` (19)
- `codexLiveTurn` (18)
- `codexLiveTurn` (18)
- `codexLiveTurn` (12)
- `codexLiveTurn` (7)
- `codexLiveTurn` (5)
- `codexLiveTurn` (5)
- `codexLiveTurn` (4)
- `codexLiveTurn` (2)
- `codexLiveTurn` (2)
- `codexLiveTurn` (2)
- `codexLiveTurn` (1)
- `codexLiveTurn` (1)
- `codexLiveTurn` (1)
- `codexLiveTurn` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4245` | Self: 0.0% (11.7ms) | Total: 16.3% (2.94s) | Samples: 11

**Called by:**
- `advance` (2616)

**Calls:**
- `freshLayoutArrays` (824)
- `freshLayoutArrays` (572)
- `freshLayoutArrays` (564)
- `freshLayoutArrays` (534)
- `freshLayoutArrays` (109)
- `freshLayoutArrays` (2)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4209` | Self: 0.0% (11.6ms) | Total: 0.3% (68.7ms) | Samples: 10

**Called by:**
- `advance` (63)

**Calls:**
- `rowEdge` (42)
- `nextDrawnRow` (8)
- `prevDrawnRow` (1)
- `rowEdge` (1)
- `rowEdge` (1)

### `WeakRef`
`[native code]` | Self: 0.0% (11.5ms) | Total: 0.0% (11.5ms) | Samples: 10

**Called by:**
- `read` (10)

### `lineCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (11.4ms) | Total: 0.0% (11.4ms) | Samples: 10

**Called by:**
- `shapeLiveRows` (10)

### `noteKeptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:46` | Self: 0.0% (11.4ms) | Total: 0.0% (11.4ms) | Samples: 10

**Called by:**
- `sorted` (10)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:770` | Self: 0.0% (11.4ms) | Total: 0.0% (11.4ms) | Samples: 10

**Called by:**
- `advance` (10)

### `includes`
`[native code]` | Self: 0.0% (11.3ms) | Total: 0.0% (11.3ms) | Samples: 10

**Called by:**
- `emitNow` (4)
- `list` (2)
- `nativeBefore` (1)
- `list` (1)
- `emitNow` (1)
- `isPullRequestCommand` (1)

### `publishRowSeq`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:104` | Self: 0.0% (11.3ms) | Total: 0.0% (11.3ms) | Samples: 10

**Called by:**
- `sorted` (10)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:177` | Self: 0.0% (11.2ms) | Total: 0.0% (11.2ms) | Samples: 10

**Called by:**
- `reduceEvent` (10)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:187` | Self: 0.0% (11.2ms) | Total: 0.0% (13.8ms) | Samples: 10

**Called by:**
- `withSubagentLines` (8)
- `turnViewFrom` (4)

**Calls:**
- `deref` (2)

### `noteKeptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:40` | Self: 0.0% (11.1ms) | Total: 0.0% (11.1ms) | Samples: 10

**Called by:**
- `turnViewFrom` (8)
- `sorted` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11991` | Self: 0.0% (11.1ms) | Total: 0.0% (15.4ms) | Samples: 10

**Called by:**
- `emit` (14)

**Calls:**
- `copyDataProperties` (4)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11953` | Self: 0.0% (11.1ms) | Total: 0.0% (12.3ms) | Samples: 10

**Called by:**
- `emit` (11)

**Calls:**
- `copyDataProperties` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10866` | Self: 0.0% (11.0ms) | Total: 0.0% (11.0ms) | Samples: 10

**Called by:**
- `reduce` (10)

### `pullRequestRowKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` | Self: 0.0% (10.9ms) | Total: 0.0% (10.9ms) | Samples: 10

**Called by:**
- `set` (10)

### `rowAirLook`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:37` | Self: 0.0% (10.9ms) | Total: 0.0% (10.9ms) | Samples: 10

**Called by:**
- `transcriptLineRow` (10)

### `LINE`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts` | Self: 0.0% (10.8ms) | Total: 0.0% (10.8ms) | Samples: 10

**Called by:**
- `layoutConversation` (10)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:184` | Self: 0.0% (10.8ms) | Total: 0.0% (11.7ms) | Samples: 9

**Called by:**
- `turnViewFrom` (6)
- `withSubagentLines` (4)

**Calls:**
- `get` (1)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4567` | Self: 0.0% (10.7ms) | Total: 0.0% (10.7ms) | Samples: 10

**Called by:**
- `codexLiveTurn` (9)
- `codexLiveTurn` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12031` | Self: 0.0% (10.7ms) | Total: 0.0% (11.8ms) | Samples: 10

**Called by:**
- `emit` (11)

**Calls:**
- `copyDataProperties` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11961` | Self: 0.0% (10.4ms) | Total: 0.0% (11.4ms) | Samples: 9

**Called by:**
- `emit` (10)

**Calls:**
- `copyDataProperties` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11928` | Self: 0.0% (10.4ms) | Total: 0.0% (10.4ms) | Samples: 10

**Called by:**
- `emit` (10)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10993` | Self: 0.0% (10.4ms) | Total: 0.0% (10.4ms) | Samples: 5

**Called by:**
- `findIndex` (5)

### `noteNotRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:129` | Self: 0.0% (10.3ms) | Total: 0.0% (11.5ms) | Samples: 9

**Called by:**
- `reduceRun` (10)

**Calls:**
- `next` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12005` | Self: 0.0% (10.3ms) | Total: 0.0% (12.3ms) | Samples: 9

**Called by:**
- `emit` (11)

**Calls:**
- `copyDataProperties` (2)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4569` | Self: 0.0% (10.2ms) | Total: 0.0% (14.7ms) | Samples: 9

**Called by:**
- `codexLiveTurn` (12)
- `codexLiveTurn` (1)

**Calls:**
- `think` (2)
- `every` (2)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4877` | Self: 0.0% (10.2ms) | Total: 0.1% (24.6ms) | Samples: 9

**Called by:**
- `shapeLiveRows` (22)

**Calls:**
- `shows` (8)
- `cloneObject` (5)

### `startsSession`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1415` | Self: 0.0% (10.2ms) | Total: 0.0% (11.3ms) | Samples: 9

**Called by:**
- `reduce` (10)

**Calls:**
- `some` (1)

### `liveWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (10.1ms) | Total: 0.0% (10.1ms) | Samples: 8

**Called by:**
- `shapeLiveTurn` (8)

### `Symbol`
`[native code]` | Self: 0.0% (10.1ms) | Total: 0.0% (10.1ms) | Samples: 9

**Called by:**
- `delete` (9)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:331` | Self: 0.0% (10.1ms) | Total: 0.4% (82.1ms) | Samples: 6

**Called by:**
- `reduceEvent` (50)
- `reduceEvent` (7)
- `reduceEvent` (6)
- `reduceEvent` (4)
- `reduceEvent` (3)
- `reduceEvent` (2)

**Calls:**
- `keepOrdered` (25)
- `keepOrdered` (14)
- `keepOrdered` (12)
- `keepOrdered` (5)
- `keepOrdered` (4)
- `keepOrdered` (2)
- `keepOrdered` (2)
- `keepOrdered` (1)
- `keepOrdered` (1)

### `compound`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:85` | Self: 0.0% (10.0ms) | Total: 0.0% (10.0ms) | Samples: 9

**Called by:**
- `list` (9)

### `turnClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (10.0ms) | Total: 0.0% (10.0ms) | Samples: 9

**Called by:**
- `shapeLiveRows` (9)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4210` | Self: 0.0% (9.9ms) | Total: 0.1% (29.7ms) | Samples: 9

**Called by:**
- `advance` (26)

**Calls:**
- `rowEdge` (7)
- `prevDrawnRow` (7)
- `nextDrawnRow` (2)
- `rowEdge` (1)

### `markAgentProgressSource`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:106` | Self: 0.0% (9.9ms) | Total: 0.0% (11.0ms) | Samples: 9

**Called by:**
- `emitNow` (10)

**Calls:**
- `noteReplace` (1)

### `every`
`[native code]` | Self: 0.0% (9.8ms) | Total: 0.2% (41.1ms) | Samples: 9

**Called by:**
- `turnViewFrom` (9)
- `compound` (9)
- `isWorkNarration` (8)
- `onlyQuietThoughts` (7)
- `liveClock` (2)
- `isTakeaway` (1)
- `shapeTurn` (1)

**Calls:**
- `(anonymous)` (9)
- `(anonymous)` (6)
- `isQuietThought` (5)
- `(anonymous)` (5)
- `(anonymous)` (2)
- `(anonymous)` (1)

### `flatMap`
`[native code]` | Self: 0.0% (9.7ms) | Total: 0.3% (65.4ms) | Samples: 9

**Called by:**
- `outside` (22)
- `renderRows` (14)
- `shapeTurn` (8)
- `shapeTurn` (7)
- `(anonymous)` (4)
- `shapeTurn` (3)
- `shownAgentNames` (2)
- `earlierRun` (1)

**Calls:**
- `flatIntoArrayWithCallback` (52)

### `lateSteersLast`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (9.7ms) | Total: 0.0% (9.7ms) | Samples: 9

**Called by:**
- `shapedTurn` (9)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11976` | Self: 0.0% (9.7ms) | Total: 0.0% (9.7ms) | Samples: 9

**Called by:**
- `emit` (9)

### `storedOverrides`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:76` | Self: 0.0% (9.7ms) | Total: 0.0% (9.7ms) | Samples: 9

**Called by:**
- `experimentArm` (9)

### `latestRunSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (9.5ms) | Total: 0.0% (9.5ms) | Samples: 9

**Called by:**
- `liveFoldHidesWork` (9)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:506` | Self: 0.0% (9.4ms) | Total: 0.0% (11.4ms) | Samples: 8

**Called by:**
- `turnViewFrom` (10)

**Calls:**
- `Set` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9965` | Self: 0.0% (9.3ms) | Total: 1.4% (258.0ms) | Samples: 9

**Called by:**
- `reduce` (233)

**Calls:**
- `reduce` (196)
- `reduce` (12)
- `reduce` (5)
- `reduce` (3)
- `reduce` (3)
- `reduce` (3)
- `reduce` (1)
- `reduce` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9919` | Self: 0.0% (9.2ms) | Total: 0.0% (9.2ms) | Samples: 9

**Called by:**
- `reduce` (9)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:801` | Self: 0.0% (9.2ms) | Total: 0.1% (27.5ms) | Samples: 8

**Called by:**
- `advance` (25)

**Calls:**
- `every` (9)
- `sameIds` (8)

### `unwrap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:231` | Self: 0.0% (9.1ms) | Total: 0.0% (9.1ms) | Samples: 8

**Called by:**
- `runIn` (8)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:842` | Self: 0.0% (9.1ms) | Total: 13.4% (2.41s) | Samples: 8

**Called by:**
- `advance` (2163)

**Calls:**
- `shapedTurn` (1628)
- `shapedTurn` (144)
- `shapedTurn` (48)
- `shapedTurn` (37)
- `shapedTurn` (36)
- `shapedTurn` (33)
- `shapedTurn` (31)
- `shapedTurn` (29)
- `shapedTurn` (22)
- `shapedTurn` (19)
- `shapedTurn` (17)
- `shapedTurn` (16)
- `shapedTurn` (16)
- `shapedTurn` (9)
- `shapedTurn` (8)
- `shapedTurn` (7)
- `shapedTurn` (6)
- `shapedTurn` (6)
- `shapedTurn` (6)
- `shapedTurn` (5)
- `shapedTurn` (5)
- `shapedTurn` (4)
- `shapedTurn` (3)
- `shapedTurn` (3)
- `shapedTurn` (3)
- `shapedTurn` (3)
- `shapedTurn` (2)
- `shapedTurn` (2)
- `shapedTurn` (2)
- `shapedTurn` (2)
- `shapedTurn` (1)
- `shapedTurn` (1)
- `shapedTurn` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:609` | Self: 0.0% (9.1ms) | Total: 0.0% (9.1ms) | Samples: 8

**Called by:**
- `advance` (8)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:562` | Self: 0.0% (9.1ms) | Total: 0.0% (9.1ms) | Samples: 8

**Called by:**
- `turnViewFrom` (8)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11021` | Self: 0.0% (9.1ms) | Total: 0.0% (9.1ms) | Samples: 8

**Called by:**
- `some` (8)

### `chunked`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:44` | Self: 0.0% (9.0ms) | Total: 0.0% (11.1ms) | Samples: 8

**Called by:**
- `say` (8)
- `think` (2)

**Calls:**
- `/(?<=\s)/` (2)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:201` | Self: 0.0% (8.9ms) | Total: 0.0% (8.9ms) | Samples: 8

**Called by:**
- `cachedToolFindings` (8)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11897` | Self: 0.0% (8.9ms) | Total: 0.0% (11.4ms) | Samples: 8

**Called by:**
- `emit` (10)

**Calls:**
- `find` (2)

### `drawsNothing`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2871` | Self: 0.0% (8.9ms) | Total: 0.0% (16.6ms) | Samples: 8

**Called by:**
- `nextDrawnRow` (10)
- `prevDrawnRow` (5)

**Calls:**
- `hidesEveryCall` (7)

### `hasMessage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:6` | Self: 0.0% (8.9ms) | Total: 0.0% (13.3ms) | Samples: 8

**Called by:**
- `visit` (12)

**Calls:**
- `isVisiblyEmptyText` (4)

### `isTakeaway`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4996` | Self: 0.0% (8.8ms) | Total: 0.0% (9.9ms) | Samples: 7

**Called by:**
- `answerAt` (6)
- `repliesIn` (2)

**Calls:**
- `split` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11932` | Self: 0.0% (8.8ms) | Total: 0.0% (13.3ms) | Samples: 8

**Called by:**
- `emit` (12)

**Calls:**
- `copyDataProperties` (4)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:518` | Self: 0.0% (8.6ms) | Total: 0.1% (20.7ms) | Samples: 8

**Called by:**
- `turnViewFrom` (19)

**Calls:**
- `isVisiblyEmptyMessage` (6)
- `delete` (5)

### `isSubagentGroup`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentRows.ts:107` | Self: 0.0% (8.6ms) | Total: 0.0% (8.6ms) | Samples: 8

**Called by:**
- `(anonymous)` (7)
- `(anonymous)` (1)

### `sameIds`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:483` | Self: 0.0% (8.6ms) | Total: 0.0% (8.6ms) | Samples: 8

**Called by:**
- `turnViewFrom` (8)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:201` | Self: 0.0% (8.5ms) | Total: 0.0% (11.8ms) | Samples: 7

**Called by:**
- `reduceEvent` (10)

**Calls:**
- `copyDataProperties` (3)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4572` | Self: 0.0% (8.5ms) | Total: 0.1% (32.1ms) | Samples: 8

**Called by:**
- `codexLiveTurn` (29)

**Calls:**
- `think` (12)
- `think` (7)
- `think` (1)
- `think` (1)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:510` | Self: 0.0% (8.5ms) | Total: 0.0% (8.5ms) | Samples: 8

**Called by:**
- `turnViewFrom` (8)

### `isLiveLine`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1881` | Self: 0.0% (8.3ms) | Total: 0.0% (8.3ms) | Samples: 8

**Called by:**
- `isLiveStep` (8)

### `activityFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` | Self: 0.0% (8.3ms) | Total: 0.0% (8.3ms) | Samples: 8

**Called by:**
- `rowFindings` (8)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2295` | Self: 0.0% (8.3ms) | Total: 0.3% (55.5ms) | Samples: 8

**Called by:**
- `shapedTurn` (50)

**Calls:**
- `steeredLiveTurn` (36)
- `steeredLiveTurn` (4)
- `steeredLiveTurn` (1)
- `steeredLiveTurn` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (8.3ms) | Total: 0.0% (8.3ms) | Samples: 8

**Called by:**
- `some` (6)
- `AcpmuxDirectClient` (1)
- `filter` (1)

### `chatThread`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:8791` | Self: 0.0% (8.3ms) | Total: 0.0% (8.3ms) | Samples: 7

**Called by:**
- `reduceEvent` (7)

### `markOneRowChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowChanges.ts:30` | Self: 0.0% (8.2ms) | Total: 0.0% (8.2ms) | Samples: 7

**Called by:**
- `sorted` (7)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:634` | Self: 0.0% (8.2ms) | Total: 0.0% (8.2ms) | Samples: 8

**Called by:**
- `advance` (8)

### `appendThought`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:317` | Self: 0.0% (8.1ms) | Total: 0.0% (15.8ms) | Samples: 7

**Called by:**
- `reduceEvent` (14)

**Calls:**
- `cloneObject` (4)
- `copyDataProperties` (3)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2270` | Self: 0.0% (8.0ms) | Total: 0.0% (8.0ms) | Samples: 7

**Called by:**
- `shapedTurn` (7)

### `turnTotals`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11284` | Self: 0.0% (8.0ms) | Total: 0.0% (8.0ms) | Samples: 8

**Called by:**
- `reduceEvent` (5)
- `reduceEvent` (3)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1544` | Self: 0.0% (7.9ms) | Total: 0.0% (7.9ms) | Samples: 7

**Called by:**
- `turnViewFrom` (7)

### `MessagePlacement`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts` | Self: 0.0% (7.9ms) | Total: 0.0% (7.9ms) | Samples: 6

**Called by:**
- `layoutConversation` (6)

### `chunked`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:47` | Self: 0.0% (7.9ms) | Total: 0.0% (7.9ms) | Samples: 7

**Called by:**
- `say` (6)
- `think` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4203` | Self: 0.0% (7.9ms) | Total: 0.0% (9.9ms) | Samples: 5

**Called by:**
- `advance` (7)

**Calls:**
- `keptPrefix` (1)
- `keptPrefix` (1)

### `reduceRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:426` | Self: 0.0% (7.9ms) | Total: 0.0% (7.9ms) | Samples: 7

**Called by:**
- `reduce` (7)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:503` | Self: 0.0% (7.9ms) | Total: 0.1% (25.6ms) | Samples: 7

**Called by:**
- `turnViewFrom` (23)

**Calls:**
- `slice` (16)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (7.8ms) | Total: 0.0% (7.8ms) | Samples: 7

**Called by:**
- `turnViewFrom` (7)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:96` | Self: 0.0% (7.8ms) | Total: 0.1% (30.1ms) | Samples: 7

**Called by:**
- `foldBackgroundRuns` (9)
- `shapeLiveRows` (8)
- `turnViewFrom` (5)
- `claudeInPlace` (2)
- `foldsInOrder` (2)
- `shapeTurn` (1)
- `shapeTurn` (1)

**Calls:**
- `settingArms` (20)
- `settingArms` (1)

### `gridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1902` | Self: 0.0% (7.8ms) | Total: 0.8% (158.0ms) | Samples: 7

**Called by:**
- `layoutConversation` (140)

**Calls:**
- `rowGridMark` (57)
- `rowMark` (32)
- `rowGridMark` (29)
- `rowGridMark` (7)
- `rowMark` (4)
- `rowGridMark` (2)
- `rowGridMark` (1)
- `rowGridMark` (1)

### `landSteer`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11434` | Self: 0.0% (7.8ms) | Total: 0.0% (7.8ms) | Samples: 7

**Called by:**
- `reduceEvent` (7)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:725` | Self: 0.0% (7.7ms) | Total: 0.8% (148.5ms) | Samples: 7

**Called by:**
- `advance` (130)

**Calls:**
- `slice` (123)

### `publish`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowUpdates.ts:22` | Self: 0.0% (7.6ms) | Total: 0.0% (7.6ms) | Samples: 7

**Called by:**
- `sorted` (7)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11699` | Self: 0.0% (7.6ms) | Total: 0.0% (7.6ms) | Samples: 7

**Called by:**
- `emitNow` (7)

### `withoutDrafts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3580` | Self: 0.0% (7.6ms) | Total: 0.0% (11.8ms) | Samples: 7

**Called by:**
- `flatIntoArrayWithCallback` (9)
- `earlierRun` (2)

**Calls:**
- `isVisiblyEmptyMessage` (2)
- `isVisiblyEmptyMessage` (1)
- `isVisiblyEmptyMessage` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11971` | Self: 0.0% (7.6ms) | Total: 0.0% (7.6ms) | Samples: 7

**Called by:**
- `emit` (7)

### `isAgentPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2158` | Self: 0.0% (7.6ms) | Total: 0.0% (7.6ms) | Samples: 7

**Called by:**
- `shapeTurn` (5)
- `shapeTurn` (2)

### `turnHeaderId`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4170` | Self: 0.0% (7.6ms) | Total: 0.0% (7.6ms) | Samples: 7

**Called by:**
- `(anonymous)` (4)
- `shapeLiveRows` (3)

### `max`
`[native code]` | Self: 0.0% (7.6ms) | Total: 0.0% (7.6ms) | Samples: 6

**Called by:**
- `retainVisibleReplies` (4)
- `turnViewFrom` (1)
- `(module)` (1)

### `lex`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:514` | Self: 0.0% (7.6ms) | Total: 0.0% (9.8ms) | Samples: 7

**Called by:**
- `simpleCommands` (9)

**Calls:**
- `readWord` (1)
- `slice` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4404` | Self: 0.0% (7.6ms) | Total: 0.0% (7.6ms) | Samples: 7

**Called by:**
- `shapeLiveRows` (7)

### `latestRunSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4906` | Self: 0.0% (7.5ms) | Total: 0.0% (7.5ms) | Samples: 7

**Called by:**
- `liveFoldHidesWork` (7)

### `turnWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:140` | Self: 0.0% (7.5ms) | Total: 0.0% (8.7ms) | Samples: 7

**Called by:**
- `shapeTurn` (8)

**Calls:**
- `spanTimes` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4434` | Self: 0.0% (7.5ms) | Total: 0.0% (12.0ms) | Samples: 5

**Called by:**
- `advance` (9)

**Calls:**
- `copyDataProperties` (4)

### `compound`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:120` | Self: 0.0% (7.5ms) | Total: 0.0% (7.5ms) | Samples: 7

**Called by:**
- `list` (7)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4423` | Self: 0.0% (7.4ms) | Total: 0.0% (7.4ms) | Samples: 7

**Called by:**
- `advance` (7)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11975` | Self: 0.0% (7.4ms) | Total: 0.0% (8.7ms) | Samples: 6

**Called by:**
- `emit` (7)

**Calls:**
- `copyDataProperties` (1)

### `isIncomingRunLine`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2867` | Self: 0.0% (7.4ms) | Total: 0.0% (7.4ms) | Samples: 7

**Called by:**
- `isLineRow` (6)
- `rowGridMark` (1)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (7.2ms) | Total: 0.0% (7.2ms) | Samples: 7

**Called by:**
- `codexLiveTurn` (7)

### `noteKeptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:45` | Self: 0.0% (7.2ms) | Total: 0.0% (7.2ms) | Samples: 6

**Called by:**
- `sorted` (6)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4328` | Self: 0.0% (7.2ms) | Total: 0.0% (7.2ms) | Samples: 6

**Called by:**
- `advance` (6)

### `markPullRequestActivityVersion`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:434` | Self: 0.0% (7.1ms) | Total: 0.0% (7.1ms) | Samples: 7

**Called by:**
- `sorted` (7)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10989` | Self: 0.0% (7.1ms) | Total: 0.0% (8.2ms) | Samples: 7

**Called by:**
- `reduce` (8)

**Calls:**
- `isPlumbingCall` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12013` | Self: 0.0% (7.0ms) | Total: 0.0% (10.4ms) | Samples: 6

**Called by:**
- `emit` (9)

**Calls:**
- `copyDataProperties` (3)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1404` | Self: 0.0% (7.0ms) | Total: 0.0% (7.0ms) | Samples: 6

**Called by:**
- `turnViewFrom` (6)

### `lastWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:147` | Self: 0.0% (7.0ms) | Total: 0.0% (7.0ms) | Samples: 6

**Called by:**
- `shapeTurn` (6)

### `hiddenInBackground`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` | Self: 0.0% (7.0ms) | Total: 0.0% (7.0ms) | Samples: 7

**Called by:**
- `turnViewFrom` (7)

### `Map`
`[native code]` | Self: 0.0% (7.0ms) | Total: 0.0% (7.0ms) | Samples: 6

**Called by:**
- `createSimulation` (4)
- `settleNextSteps` (1)
- `settleNextSteps` (1)

### `continuationStart`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4243` | Self: 0.0% (7.0ms) | Total: 0.0% (16.2ms) | Samples: 6

**Called by:**
- `turnClock` (14)

**Calls:**
- `isVisiblyEmptyMessage` (6)
- `isVisiblyEmptyMessage` (2)

### `markPullRequestCommandVersion`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:437` | Self: 0.0% (7.0ms) | Total: 0.0% (7.0ms) | Samples: 6

**Called by:**
- `sorted` (6)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4172` | Self: 0.0% (6.9ms) | Total: 0.0% (11.1ms) | Samples: 5

**Called by:**
- `findIndex` (9)

**Calls:**
- `turnHeaderId` (4)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:211` | Self: 0.0% (6.9ms) | Total: 0.0% (8.9ms) | Samples: 6

**Called by:**
- `reduceEvent` (8)

**Calls:**
- `copyDataProperties` (2)

### `stopSeesTurnOpen`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9370` | Self: 0.0% (6.9ms) | Total: 0.0% (6.9ms) | Samples: 6

**Called by:**
- `reduceEvent` (4)
- `reduceEvent` (2)

### `compound`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:115` | Self: 0.0% (6.9ms) | Total: 0.0% (6.9ms) | Samples: 6

**Called by:**
- `list` (6)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:349` | Self: 0.0% (6.8ms) | Total: 0.0% (6.8ms) | Samples: 6

**Called by:**
- `(module)` (6)

### `finish`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:45` | Self: 0.0% (6.8ms) | Total: 0.0% (6.8ms) | Samples: 6

**Called by:**
- `layoutConversation` (6)

### `/(?<![\w/.:#-])([\w-][\w.-]*)\/([\w.-]+)#(\d+)\b/g`
`[native code]` | Self: 0.0% (6.8ms) | Total: 0.0% (6.8ms) | Samples: 6

**Called by:**
- `toolFindings` (5)
- `next` (1)

### `lex`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:517` | Self: 0.0% (6.8ms) | Total: 0.0% (9.3ms) | Samples: 6

**Called by:**
- `simpleCommands` (8)

**Calls:**
- `test` (1)
- `/^\d+$/` (1)

### `delete`
`[native code]` | Self: 0.0% (6.8ms) | Total: 0.0% (6.8ms) | Samples: 6

**Called by:**
- `retainVisibleReplies` (5)
- `noteNotRun` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:167` | Self: 0.0% (6.7ms) | Total: 0.1% (21.3ms) | Samples: 6

**Called by:**
- `reduceEvent` (19)

**Calls:**
- `toolDiffs` (8)
- `toolDiffs` (4)
- `toolDiffs` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:21` | Self: 0.0% (6.7ms) | Total: 0.0% (6.7ms) | Samples: 6

**Called by:**
- `filter` (6)

### `callText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:129` | Self: 0.0% (6.7ms) | Total: 0.0% (6.7ms) | Samples: 6

**Called by:**
- `pullRequestSourceCommand` (6)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:292` | Self: 0.0% (6.7ms) | Total: 0.0% (6.7ms) | Samples: 6

**Called by:**
- `reduceEvent` (6)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9893` | Self: 0.0% (6.7ms) | Total: 9.2% (1.66s) | Samples: 6

**Called by:**
- `seekReplay` (1485)

**Calls:**
- `reduceEvent` (235)
- `reduceEvent` (233)
- `reduceEvent` (109)
- `reduceEvent` (104)
- `reduceEvent` (68)
- `reduceEvent` (59)
- `reduceEvent` (37)
- `reduceEvent` (27)
- `reduceEvent` (27)
- `reduceEvent` (26)
- `reduceEvent` (25)
- `reduceEvent` (25)
- `reduceEvent` (24)
- `reduceEvent` (23)
- `reduceEvent` (21)
- `reduceEvent` (18)
- `reduceEvent` (17)
- `reduceEvent` (17)
- `reduceEvent` (16)
- `reduceEvent` (15)
- `reduceEvent` (14)
- `reduceEvent` (13)
- `reduceEvent` (11)
- `reduceEvent` (11)
- `reduceEvent` (10)
- `reduceEvent` (10)
- `reduceEvent` (9)
- `reduceEvent` (9)
- `reduceEvent` (8)
- `reduceEvent` (8)
- `reduceEvent` (8)
- `reduceEvent` (8)
- `reduceEvent` (7)
- `reduceEvent` (7)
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

### `namedIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:879` | Self: 0.0% (6.7ms) | Total: 0.0% (6.7ms) | Samples: 6

**Called by:**
- `reduce` (6)

### `drawnTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3650` | Self: 0.0% (6.7ms) | Total: 0.0% (6.7ms) | Samples: 6

**Called by:**
- `shapeTurn` (6)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2925` | Self: 0.0% (6.6ms) | Total: 0.0% (6.6ms) | Samples: 5

**Called by:**
- `shapedTurn` (4)
- `notedLiveShape` (1)

### `fromEntries`
`[native code]` | Self: 0.0% (6.6ms) | Total: 0.0% (6.6ms) | Samples: 6

**Called by:**
- `takeChangedProgress` (6)

### `rowMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:242` | Self: 0.0% (6.6ms) | Total: 0.0% (6.6ms) | Samples: 6

**Called by:**
- `gridMark` (4)
- `noticeUnderFooter` (2)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4583` | Self: 0.0% (6.6ms) | Total: 0.1% (28.6ms) | Samples: 6

**Called by:**
- `codexLiveTurn` (22)
- `codexLiveTurn` (4)

**Calls:**
- `sort` (14)
- `filter` (6)

### `isReply`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1870` | Self: 0.0% (6.5ms) | Total: 0.0% (14.4ms) | Samples: 6

**Called by:**
- `isFinalAnswer` (10)
- `steerDialogueIn` (2)
- `repliesIn` (1)

**Calls:**
- `isVisiblyEmptyText` (3)
- `isAnswer` (2)
- `isVisiblyEmptyText` (1)
- `isAnswer` (1)

### `steadyRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1608` | Self: 0.0% (6.5ms) | Total: 0.5% (100.4ms) | Samples: 6

**Called by:**
- `shapedTurn` (92)

**Calls:**
- `sameShape` (55)
- `sameShape` (13)
- `sameShape` (10)
- `sameShape` (5)
- `sameShape` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:601` | Self: 0.0% (6.5ms) | Total: 0.0% (6.5ms) | Samples: 6

**Called by:**
- `advance` (6)

### `with`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:56` | Self: 0.0% (6.5ms) | Total: 0.0% (6.5ms) | Samples: 6

**Called by:**
- `nextSeq` (6)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:986` | Self: 0.0% (6.5ms) | Total: 0.1% (29.4ms) | Samples: 6

**Called by:**
- `advance` (27)

**Calls:**
- `noteKeptPrefix` (10)
- `noteKeptPrefix` (8)
- `noteKeptPrefix` (2)
- `noteKeptPrefix` (1)

### `reduceRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` | Self: 0.0% (6.5ms) | Total: 0.0% (6.5ms) | Samples: 6

**Called by:**
- `reduce` (6)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11023` | Self: 0.0% (6.4ms) | Total: 0.0% (6.4ms) | Samples: 6

**Called by:**
- `reduce` (6)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4307` | Self: 0.0% (6.4ms) | Total: 1.3% (235.3ms) | Samples: 6

**Called by:**
- `advance` (209)

**Calls:**
- `gridMark` (140)
- `gridMark` (35)
- `gridMark` (20)
- `gridMark` (7)
- `gridMark` (1)

### `withRetry`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3716` | Self: 0.0% (6.4ms) | Total: 0.0% (8.9ms) | Samples: 6

**Called by:**
- `notedLiveShape` (8)

**Calls:**
- `find` (2)

### `sameShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1647` | Self: 0.0% (6.4ms) | Total: 0.0% (6.4ms) | Samples: 6

**Called by:**
- `steadyRows` (3)
- `sameShape` (3)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11934` | Self: 0.0% (6.4ms) | Total: 0.0% (6.4ms) | Samples: 6

**Called by:**
- `emit` (6)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:289` | Self: 0.0% (6.4ms) | Total: 0.0% (6.4ms) | Samples: 6

**Called by:**
- `reduceEvent` (3)
- `reduceEvent` (2)
- `reduceEvent` (1)

### `hidesEveryCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:30` | Self: 0.0% (6.3ms) | Total: 0.2% (44.6ms) | Samples: 6

**Called by:**
- `(anonymous)` (18)
- `shows` (8)
- `drawsNothing` (7)
- `prevDrawnRow` (3)
- `(anonymous)` (2)
- `layoutConversation` (1)
- `layoutConversation` (1)

**Calls:**
- `visibleToolItems` (30)
- `visibleToolItems` (4)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:267` | Self: 0.0% (6.3ms) | Total: 0.0% (6.3ms) | Samples: 6

**Called by:**
- `(anonymous)` (5)
- `shapedTurn` (1)

### `isWorkNarration`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5006` | Self: 0.0% (6.3ms) | Total: 0.0% (6.3ms) | Samples: 6

**Called by:**
- `isTakeaway` (6)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:301` | Self: 0.0% (6.3ms) | Total: 1.5% (278.0ms) | Samples: 6

**Called by:**
- `reduceEvent` (212)
- `reduceEvent` (15)
- `reduceEvent` (9)
- `endAssistantSegment` (8)
- `markBackgroundCall` (6)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)

**Calls:**
- `pullRequestRowKey` (236)
- `pullRequestRowKey` (10)
- `pullRequestRowKey` (1)

### `record`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:115` | Self: 0.0% (6.2ms) | Total: 0.0% (6.2ms) | Samples: 6

**Called by:**
- `turnEnd` (2)
- `(anonymous)` (2)
- `turnEnd` (1)
- `(anonymous)` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:676` | Self: 0.0% (6.2ms) | Total: 0.5% (107.8ms) | Samples: 6

**Called by:**
- `advance` (91)

**Calls:**
- `read` (40)
- `read` (20)
- `read` (6)
- `read` (6)
- `read` (4)
- `foldedBackgroundIds` (2)
- `read` (2)
- `read` (2)
- `read` (2)
- `read` (1)

### `matchAll`
`[native code]` | Self: 0.0% (6.2ms) | Total: 0.0% (6.2ms) | Samples: 6

**Called by:**
- `toolFindings` (4)
- `toolFindings` (1)
- `toolFindings` (1)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11706` | Self: 0.0% (6.2ms) | Total: 0.0% (8.3ms) | Samples: 5

**Called by:**
- `emitNow` (7)

**Calls:**
- `sameUsageStats` (2)

### `takeChangedProgress`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:91` | Self: 0.0% (6.1ms) | Total: 0.0% (8.1ms) | Samples: 6

**Called by:**
- `emitNow` (8)

**Calls:**
- `clear` (2)

### `update`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:37` | Self: 0.0% (6.1ms) | Total: 0.0% (9.6ms) | Samples: 6

**Called by:**
- `toolEnd` (5)
- `tool` (2)
- `(anonymous)` (1)
- `(anonymous)` (1)

**Calls:**
- `copyDataProperties` (3)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12014` | Self: 0.0% (6.1ms) | Total: 0.0% (8.2ms) | Samples: 6

**Called by:**
- `emit` (8)

**Calls:**
- `copyDataProperties` (2)

### `isPullRequestCommand`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:148` | Self: 0.0% (6.0ms) | Total: 0.0% (7.2ms) | Samples: 5

**Called by:**
- `(anonymous)` (6)

**Calls:**
- `slice` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:689` | Self: 0.0% (5.9ms) | Total: 0.0% (8.1ms) | Samples: 5

**Called by:**
- `advance` (7)

**Calls:**
- `keptPrefix` (2)

### `views`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:917` | Self: 0.0% (5.9ms) | Total: 0.0% (5.9ms) | Samples: 5

**Called by:**
- `publishedSubagentViews` (5)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:703` | Self: 0.0% (5.9ms) | Total: 0.1% (32.8ms) | Samples: 4

**Called by:**
- `advance` (28)

**Calls:**
- `firstDateUnchanged` (21)
- `firstDateUnchanged` (3)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2291` | Self: 0.0% (5.8ms) | Total: 0.0% (5.8ms) | Samples: 5

**Called by:**
- `shapedTurn` (5)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9926` | Self: 0.0% (5.8ms) | Total: 0.0% (10.1ms) | Samples: 5

**Called by:**
- `reduce` (9)

**Calls:**
- `/(?:edit\|write\|patch\|replace\|notebookedit)/` (4)

### `/&&\|\\|\\|\|\$\(\|[;\n&\|()]\|(?:(?:\\[^\s]\|(?!\$\()[^\s;&\|()]))+/g`
`[native code]` | Self: 0.0% (5.8ms) | Total: 0.0% (5.8ms) | Samples: 5

**Called by:**
- `shellCommands` (5)

### `copyLayoutRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4081` | Self: 0.0% (5.8ms) | Total: 1.6% (288.7ms) | Samples: 5

**Called by:**
- `freshLayoutArrays` (261)

**Calls:**
- `set` (180)
- `subarray` (76)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:255` | Self: 0.0% (5.7ms) | Total: 0.0% (5.7ms) | Samples: 5

**Called by:**
- `reduceEvent` (5)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:505` | Self: 0.0% (5.7ms) | Total: 0.0% (5.7ms) | Samples: 5

**Called by:**
- `map` (5)

### `transcriptGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:332` | Self: 0.0% (5.7ms) | Total: 0.0% (5.7ms) | Samples: 5

**Called by:**
- `layoutConversation` (5)

### `now`
`[native code]` | Self: 0.0% (5.6ms) | Total: 0.0% (5.6ms) | Samples: 5

**Called by:**
- `(module)` (4)
- `(module)` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11022` | Self: 0.0% (5.6ms) | Total: 0.0% (5.6ms) | Samples: 5

**Called by:**
- `reduce` (5)

### `hiddenInBackground`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts:202` | Self: 0.0% (5.6ms) | Total: 0.0% (5.6ms) | Samples: 5

**Called by:**
- `(anonymous)` (5)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12002` | Self: 0.0% (5.6ms) | Total: 0.0% (5.6ms) | Samples: 5

**Called by:**
- `emit` (5)

### `turnCopyParts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:27` | Self: 0.0% (5.6ms) | Total: 0.0% (5.6ms) | Samples: 5

**Called by:**
- `shapeTurn` (5)

### `supersededFooters`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3480` | Self: 0.0% (5.6ms) | Total: 0.0% (5.6ms) | Samples: 5

**Called by:**
- `shapedTurn` (5)

### `chatThread`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (5.6ms) | Total: 0.0% (5.6ms) | Samples: 5

**Called by:**
- `reduceEvent` (5)

### `isVisiblyEmptyMessage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` | Self: 0.0% (5.6ms) | Total: 0.0% (5.6ms) | Samples: 5

**Called by:**
- `shapedTurn` (2)
- `shapedTurn` (2)
- `answeringPerson` (1)

### `steadyRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1619` | Self: 0.0% (5.6ms) | Total: 0.0% (5.6ms) | Samples: 5

**Called by:**
- `shapedTurn` (5)

### `joins`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:265` | Self: 0.0% (5.6ms) | Total: 0.2% (48.9ms) | Samples: 5

**Called by:**
- `foldMessageRuns` (44)

**Calls:**
- `member` (23)
- `member` (16)

### `clearTimeout`
`[native code]` | Self: 0.0% (5.6ms) | Total: 0.0% (5.6ms) | Samples: 5

**Called by:**
- `emitNow` (5)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2867` | Self: 0.0% (5.5ms) | Total: 0.0% (7.9ms) | Samples: 5

**Called by:**
- `notedLiveShape` (4)
- `shapedTurn` (3)

**Calls:**
- `editsCard` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2546` | Self: 0.0% (5.5ms) | Total: 0.0% (6.5ms) | Samples: 5

**Called by:**
- `shapedTurn` (5)
- `notedLiveShape` (1)

**Calls:**
- `isStopped` (1)

### `views`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` | Self: 0.0% (5.5ms) | Total: 0.0% (5.5ms) | Samples: 5

**Called by:**
- `publishedSubagentViews` (5)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:975` | Self: 0.0% (5.5ms) | Total: 0.0% (5.5ms) | Samples: 5

**Called by:**
- `advance` (5)

### `isEditTool`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:358` | Self: 0.0% (5.5ms) | Total: 0.0% (5.5ms) | Samples: 4

**Called by:**
- `keepsOwnRow` (2)
- `turnChangedFiles` (1)
- `(anonymous)` (1)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:360` | Self: 0.0% (5.5ms) | Total: 0.0% (5.5ms) | Samples: 5

**Called by:**
- `set` (5)

### `foldsInOrder`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5197` | Self: 0.0% (5.5ms) | Total: 0.0% (14.1ms) | Samples: 5

**Called by:**
- `shapedTurn` (6)
- `steeredLiveTurn` (5)
- `shapeTurn` (2)

**Calls:**
- `experimentArm` (4)
- `experimentArm` (2)
- `experimentArm` (1)
- `experimentArm` (1)

### `opensBackgroundTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2003` | Self: 0.0% (5.4ms) | Total: 0.0% (5.4ms) | Samples: 5

**Called by:**
- `gridMark` (5)

### `noticeUnderFooter`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1956` | Self: 0.0% (5.4ms) | Total: 0.1% (18.2ms) | Samples: 5

**Called by:**
- `gridMark` (16)

**Calls:**
- `rowMark` (4)
- `rowMark` (4)
- `rowMark` (2)
- `rowMark` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3360` | Self: 0.0% (5.4ms) | Total: 0.0% (5.4ms) | Samples: 5

**Called by:**
- `flatIntoArrayWithCallback` (5)

### `lex`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:466` | Self: 0.0% (5.4ms) | Total: 0.0% (5.4ms) | Samples: 5

**Called by:**
- `simpleCommands` (5)

### `liveLineFrame`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:123` | Self: 0.0% (5.4ms) | Total: 0.0% (5.4ms) | Samples: 5

**Called by:**
- `codexLiveTurn` (5)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1516` | Self: 0.0% (5.4ms) | Total: 0.0% (5.4ms) | Samples: 5

**Called by:**
- `turnViewFrom` (5)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4430` | Self: 0.0% (5.4ms) | Total: 0.0% (5.4ms) | Samples: 5

**Called by:**
- `advance` (5)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:320` | Self: 0.0% (5.3ms) | Total: 0.0% (13.3ms) | Samples: 5

**Called by:**
- `reduceEvent` (6)
- `reduceEvent` (4)
- `reduceEvent` (1)

**Calls:**
- `noteChange` (3)
- `noteChange` (2)
- `noteChange` (1)

### `readCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/renderCall.ts:52` | Self: 0.0% (5.3ms) | Total: 0.0% (8.8ms) | Samples: 5

**Called by:**
- `renderCall` (8)

**Calls:**
- `/(?:^\|[_./:\s])(?:html_)?render(?:\s*\([^)]*\))?$/i` (3)

### `supersededFooters`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (5.2ms) | Total: 0.0% (5.2ms) | Samples: 5

**Called by:**
- `shapedTurn` (5)

### `isWorkNarration`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5007` | Self: 0.0% (5.2ms) | Total: 0.0% (6.1ms) | Samples: 5

**Called by:**
- `isTakeaway` (6)

**Calls:**
- `/\.{3,}\|\u2026/g` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11985` | Self: 0.0% (5.2ms) | Total: 0.0% (14.2ms) | Samples: 5

**Called by:**
- `emit` (13)

**Calls:**
- `includes` (4)
- `copyDataProperties` (4)

### `shapedLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3641` | Self: 0.0% (5.1ms) | Total: 0.0% (5.1ms) | Samples: 5

**Called by:**
- `shapedTurn` (5)

### `earlierRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (5.1ms) | Total: 0.0% (5.1ms) | Samples: 5

**Called by:**
- `liveFoldHidesWork` (5)

### `bareWorked`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (5.1ms) | Total: 0.0% (5.1ms) | Samples: 5

**Called by:**
- `turnViewFrom` (5)

### `keys`
`[native code]` | Self: 0.0% (5.0ms) | Total: 0.0% (5.0ms) | Samples: 4

**Called by:**
- `citeBackground` (2)
- `emitNow` (1)
- `mergeToolItem` (1)

### `shellCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:9` | Self: 0.0% (5.0ms) | Total: 0.0% (5.0ms) | Samples: 5

**Called by:**
- `pullRequestSourceCommand` (5)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:299` | Self: 0.0% (5.0ms) | Total: 0.0% (5.0ms) | Samples: 5

**Called by:**
- `reduceEvent` (5)

### `record`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:116` | Self: 0.0% (5.0ms) | Total: 0.0% (5.0ms) | Samples: 5

**Called by:**
- `tool` (2)
- `toolEnd` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:348` | Self: 0.0% (5.0ms) | Total: 0.0% (5.0ms) | Samples: 4

**Called by:**
- `(module)` (4)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:519` | Self: 0.0% (4.8ms) | Total: 0.0% (4.8ms) | Samples: 5

**Called by:**
- `turnViewFrom` (5)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2359` | Self: 0.0% (4.8ms) | Total: 0.2% (43.0ms) | Samples: 4

**Called by:**
- `shapedTurn` (39)

**Calls:**
- `turnFoldStyle` (27)
- `isAgentPrompt` (5)
- `turnFoldStyle` (3)

### `settleNextSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1105` | Self: 0.0% (4.7ms) | Total: 0.0% (4.7ms) | Samples: 4

**Called by:**
- `turnViewFrom` (4)

### `keepsReplyRoom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2738` | Self: 0.0% (4.7ms) | Total: 0.0% (4.7ms) | Samples: 4

**Called by:**
- `rowEdge` (4)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11964` | Self: 0.0% (4.7ms) | Total: 0.0% (8.9ms) | Samples: 4

**Called by:**
- `emit` (8)

**Calls:**
- `copyDataProperties` (4)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2879` | Self: 0.0% (4.6ms) | Total: 0.0% (4.6ms) | Samples: 4

**Called by:**
- `notedLiveShape` (4)

### `markOneRowChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowChanges.ts:32` | Self: 0.0% (4.6ms) | Total: 0.0% (4.6ms) | Samples: 4

**Called by:**
- `sorted` (4)

### `isPullRequestCommand`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts` | Self: 0.0% (4.6ms) | Total: 0.0% (4.6ms) | Samples: 4

**Called by:**
- `(anonymous)` (4)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11905` | Self: 0.0% (4.6ms) | Total: 13.5% (2.44s) | Samples: 4

**Called by:**
- `emit` (2193)

**Calls:**
- `sorted` (1765)
- `sorted` (273)
- `sorted` (79)
- `sorted` (33)
- `sorted` (10)
- `sorted` (7)
- `sorted` (7)
- `sorted` (6)
- `sorted` (4)
- `sorted` (3)
- `sorted` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10682` | Self: 0.0% (4.6ms) | Total: 0.0% (5.8ms) | Samples: 4

**Called by:**
- `reduce` (5)

**Calls:**
- `delete` (1)

### `headsIncomingTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1938` | Self: 0.0% (4.6ms) | Total: 0.0% (4.6ms) | Samples: 4

**Called by:**
- `gridMark` (4)

### `markTranscriptSummaryVersion`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:440` | Self: 0.0% (4.6ms) | Total: 0.0% (4.6ms) | Samples: 4

**Called by:**
- `sorted` (4)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10776` | Self: 0.0% (4.6ms) | Total: 0.0% (5.5ms) | Samples: 4

**Called by:**
- `reduce` (5)

**Calls:**
- `commandsFromUpdate` (1)

### `lex`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts` | Self: 0.0% (4.6ms) | Total: 0.0% (4.6ms) | Samples: 4

**Called by:**
- `simpleCommands` (4)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2309` | Self: 0.0% (4.6ms) | Total: 0.0% (12.3ms) | Samples: 4

**Called by:**
- `shapedTurn` (11)

**Calls:**
- `find` (7)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:196` | Self: 0.0% (4.5ms) | Total: 0.0% (4.5ms) | Samples: 4

**Called by:**
- `cachedToolFindings` (4)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1457` | Self: 0.0% (4.5ms) | Total: 0.0% (17.6ms) | Samples: 4

**Called by:**
- `turnViewFrom` (16)

**Calls:**
- `lateSteersLast` (9)
- `lateSteersLast` (2)
- `lateSteersLast` (1)

### `cachedToolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` | Self: 0.0% (4.5ms) | Total: 0.0% (4.5ms) | Samples: 4

**Called by:**
- `activityFindings` (4)

### `cachedToolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:359` | Self: 0.0% (4.5ms) | Total: 0.0% (4.5ms) | Samples: 4

**Called by:**
- `activityFindings` (4)

### `out`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2565` | Self: 0.0% (4.5ms) | Total: 0.0% (15.0ms) | Samples: 4

**Called by:**
- `(anonymous)` (10)
- `(anonymous)` (4)

**Calls:**
- `staysOut` (4)
- `staysOut` (4)
- `staysOut` (2)

### `codexRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (4.5ms) | Total: 0.0% (4.5ms) | Samples: 4

**Called by:**
- `shapeAs` (4)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:948` | Self: 0.0% (4.5ms) | Total: 0.0% (9.8ms) | Samples: 4

**Called by:**
- `some` (9)

**Calls:**
- `isVisiblyEmptyMessage` (4)
- `isVisiblyEmptyMessage` (1)

### `base`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:133` | Self: 0.0% (4.5ms) | Total: 0.0% (4.5ms) | Samples: 4

**Called by:**
- `unwrap` (4)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:386` | Self: 0.0% (4.5ms) | Total: 1.2% (217.0ms) | Samples: 4

**Called by:**
- `reduceEvent` (196)

**Calls:**
- `reduceRun` (127)
- `reduceRun` (42)
- `reduceRun` (7)
- `reduceRun` (6)
- `reduceRun` (4)
- `reduceRun` (3)
- `reduceRun` (1)
- `reduceRun` (1)
- `reduceRun` (1)

### `record`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:112` | Self: 0.0% (4.5ms) | Total: 0.0% (4.5ms) | Samples: 4

**Called by:**
- `started` (1)
- `forEach` (1)
- `tool` (1)
- `longRun` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12012` | Self: 0.0% (4.4ms) | Total: 0.1% (19.9ms) | Samples: 4

**Called by:**
- `emit` (18)

**Calls:**
- `shownQueue` (14)

### `views`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:916` | Self: 0.0% (4.4ms) | Total: 0.0% (4.4ms) | Samples: 4

**Called by:**
- `publishedSubagentViews` (4)

### `reduceRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:425` | Self: 0.0% (4.4ms) | Total: 0.0% (4.4ms) | Samples: 4

**Called by:**
- `reduce` (4)

### `startedTasks`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/taskLines.ts:18` | Self: 0.0% (4.4ms) | Total: 0.0% (4.4ms) | Samples: 4

**Called by:**
- `shapeTurn` (4)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11950` | Self: 0.0% (4.4ms) | Total: 0.0% (8.7ms) | Samples: 4

**Called by:**
- `emit` (8)

**Calls:**
- `copyDataProperties` (4)

### `wokenUnderFooter`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1963` | Self: 0.0% (4.4ms) | Total: 0.0% (4.4ms) | Samples: 4

**Called by:**
- `gridMark` (4)

### `lex`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:518` | Self: 0.0% (4.4ms) | Total: 0.0% (5.4ms) | Samples: 4

**Called by:**
- `simpleCommands` (5)

**Calls:**
- `push` (1)

### `visibleToolItems`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:23` | Self: 0.0% (4.4ms) | Total: 0.0% (4.4ms) | Samples: 4

**Called by:**
- `hidesEveryCall` (4)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2792` | Self: 0.0% (4.4ms) | Total: 0.1% (33.2ms) | Samples: 4

**Called by:**
- `shapedTurn` (16)
- `notedLiveShape` (15)

**Calls:**
- `outside` (22)
- `flatIntoArrayWithCallback` (5)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12007` | Self: 0.0% (4.4ms) | Total: 0.0% (8.3ms) | Samples: 4

**Called by:**
- `emit` (8)

**Calls:**
- `copyDataProperties` (4)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1564` | Self: 0.0% (4.3ms) | Total: 0.8% (155.8ms) | Samples: 4

**Called by:**
- `turnViewFrom` (144)

**Calls:**
- `steadyRows` (92)
- `steadyRows` (36)
- `steadyRows` (5)
- `steadyRows` (3)
- `steadyRows` (2)
- `steadyRows` (1)
- `steadyRows` (1)

### `rowMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts` | Self: 0.0% (4.3ms) | Total: 0.0% (4.3ms) | Samples: 4

**Called by:**
- `noticeUnderFooter` (4)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:288` | Self: 0.0% (4.3ms) | Total: 0.0% (4.3ms) | Samples: 4

**Called by:**
- `reduceEvent` (2)
- `reduceEvent` (1)
- `reduceEvent` (1)

### `codexRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4927` | Self: 0.0% (4.3ms) | Total: 0.0% (4.3ms) | Samples: 4

**Called by:**
- `shapeAs` (4)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:387` | Self: 0.0% (4.3ms) | Total: 0.0% (5.5ms) | Samples: 4

**Called by:**
- `runIn` (5)

**Calls:**
- `test` (1)

### `turnWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:142` | Self: 0.0% (4.3ms) | Total: 0.0% (4.3ms) | Samples: 4

**Called by:**
- `shapeTurn` (4)

### `get`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/shared/rowMemo.ts:28` | Self: 0.0% (4.3ms) | Total: 0.0% (4.3ms) | Samples: 4

**Called by:**
- `member` (4)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2606` | Self: 0.0% (4.3ms) | Total: 0.0% (5.3ms) | Samples: 4

**Called by:**
- `shapedTurn` (3)
- `notedLiveShape` (2)

**Calls:**
- `filter` (1)

### `noticeOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:66` | Self: 0.0% (4.3ms) | Total: 0.0% (4.3ms) | Samples: 4

**Called by:**
- `appendLaneNotice` (4)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:243` | Self: 0.0% (4.3ms) | Total: 0.0% (4.3ms) | Samples: 3

**Called by:**
- `map` (3)

### `clear`
`[native code]` | Self: 0.0% (4.3ms) | Total: 0.0% (4.3ms) | Samples: 4

**Called by:**
- `takeChangedProgress` (2)
- `reduceEvent` (1)
- `reduceEvent` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:603` | Self: 0.0% (4.3ms) | Total: 0.0% (4.3ms) | Samples: 4

**Called by:**
- `advance` (4)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11956` | Self: 0.0% (4.3ms) | Total: 0.0% (7.9ms) | Samples: 3

**Called by:**
- `emit` (6)

**Calls:**
- `copyDataProperties` (3)

### `tailGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts` | Self: 0.0% (4.3ms) | Total: 0.0% (4.3ms) | Samples: 4

**Called by:**
- `layoutConversation` (4)

### `serialOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowChanges.ts:17` | Self: 0.0% (4.3ms) | Total: 0.0% (4.3ms) | Samples: 4

**Called by:**
- `markOneRowChange` (3)
- `markOneRowChange` (1)

### `isRetryablePrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (4.3ms) | Total: 0.0% (4.3ms) | Samples: 4

**Called by:**
- `retryTargetAt` (4)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11966` | Self: 0.0% (4.3ms) | Total: 0.0% (6.7ms) | Samples: 4

**Called by:**
- `emit` (6)

**Calls:**
- `copyDataProperties` (2)

### `copyLayoutRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4085` | Self: 0.0% (4.2ms) | Total: 1.3% (245.4ms) | Samples: 4

**Called by:**
- `freshLayoutArrays` (221)

**Calls:**
- `set` (168)
- `subarray` (49)

### `staysOut`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3440` | Self: 0.0% (4.2ms) | Total: 0.0% (4.2ms) | Samples: 4

**Called by:**
- `out` (4)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:869` | Self: 0.0% (4.2ms) | Total: 0.0% (12.0ms) | Samples: 4

**Called by:**
- `advance` (11)

**Calls:**
- `appendLaneNotice` (7)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10350` | Self: 0.0% (4.2ms) | Total: 0.0% (4.2ms) | Samples: 4

**Called by:**
- `reduce` (4)

### `/(?:edit\|write\|patch\|replace\|notebookedit)/`
`[native code]` | Self: 0.0% (4.2ms) | Total: 0.0% (4.2ms) | Samples: 4

**Called by:**
- `reduceEvent` (4)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:132` | Self: 0.0% (4.2ms) | Total: 0.0% (5.4ms) | Samples: 4

**Called by:**
- `every` (5)

**Calls:**
- `/^[A-Za-z_]\w*=$/` (1)

### `toolDiffs`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts` | Self: 0.0% (4.2ms) | Total: 0.0% (4.2ms) | Samples: 4

**Called by:**
- `mergeToolItem` (4)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2543` | Self: 0.0% (4.2ms) | Total: 0.0% (4.2ms) | Samples: 4

**Called by:**
- `shapedTurn` (4)

### `callText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:128` | Self: 0.0% (4.2ms) | Total: 0.0% (4.2ms) | Samples: 4

**Called by:**
- `pullRequestSourceCommand` (4)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2590` | Self: 0.0% (4.1ms) | Total: 0.3% (61.9ms) | Samples: 3

**Called by:**
- `notedLiveShape` (46)
- `shapedTurn` (9)

**Calls:**
- `startedTasks` (47)
- `startedTasks` (4)
- `startedTasks` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1461` | Self: 0.0% (4.1ms) | Total: 0.0% (4.1ms) | Samples: 4

**Called by:**
- `turnViewFrom` (4)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/runningTray.ts` | Self: 0.0% (4.1ms) | Total: 0.0% (4.1ms) | Samples: 4

**Called by:**
- `prefixFlatMap` (4)

### `compound`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts` | Self: 0.0% (4.1ms) | Total: 0.0% (4.1ms) | Samples: 4

**Called by:**
- `list` (4)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5018` | Self: 0.0% (4.1ms) | Total: 0.0% (7.2ms) | Samples: 3

**Called by:**
- `every` (6)

**Calls:**
- `/^(?:(?:let me\|i['\u2019]ll\|i will) (?:check\|read\|look\|inspect\|search\|run\|test\|review\|verify\|wait)\|(?:i['\u2019]m \|i am )?(?:checking\|reading\|looking\|inspecting\|searching\|running\|testing\|reviewing\|verifying\|waiting))\b/i` (3)

### `turnTotals`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11262` | Self: 0.0% (4.1ms) | Total: 0.0% (4.1ms) | Samples: 4

**Called by:**
- `reduceEvent` (3)
- `reduceEvent` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:867` | Self: 0.0% (4.1ms) | Total: 0.0% (11.1ms) | Samples: 4

**Called by:**
- `advance` (11)

**Calls:**
- `hiddenInBackground` (7)

### `callText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:127` | Self: 0.0% (4.1ms) | Total: 0.0% (5.1ms) | Samples: 4

**Called by:**
- `pullRequestSourceCommand` (5)

**Calls:**
- `/(?<!\S)(?:--body(?:-file)?\|--title\|-b\|-t)(?:=\|\s+)((?:\\[\s\S]\|"(?:[^"\\]\|\\.)*"\|'[^']*'\|[^\s\\;&\|()"'])+)/g` (1)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (4.1ms) | Total: 0.0% (4.1ms) | Samples: 4

**Called by:**
- `emitNow` (4)

### `foldSegments`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1947` | Self: 0.0% (4.1ms) | Total: 0.0% (4.1ms) | Samples: 4

**Called by:**
- `shapeTurn` (4)

### `withTail`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:66` | Self: 0.0% (4.0ms) | Total: 0.0% (5.1ms) | Samples: 4

**Called by:**
- `nextSeq` (5)

**Calls:**
- `min` (1)

### `staysOut`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (4.0ms) | Total: 0.0% (4.0ms) | Samples: 4

**Called by:**
- `out` (4)

### `keptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` | Self: 0.0% (4.0ms) | Total: 0.0% (4.0ms) | Samples: 4

**Called by:**
- `turnViewFrom` (2)
- `layoutConversation` (1)
- `prefixFlatMap` (1)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:208` | Self: 0.0% (4.0ms) | Total: 0.0% (4.0ms) | Samples: 4

**Called by:**
- `turnViewFrom` (2)
- `withSubagentLines` (2)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:305` | Self: 0.0% (3.8ms) | Total: 0.0% (3.8ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `noteChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:465` | Self: 0.0% (3.7ms) | Total: 0.0% (3.7ms) | Samples: 2

**Called by:**
- `set` (2)

### `compound`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:132` | Self: 0.0% (3.7ms) | Total: 0.0% (13.5ms) | Samples: 3

**Called by:**
- `list` (12)

**Calls:**
- `every` (9)

### `holdEdit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (3.7ms) | Total: 0.0% (3.7ms) | Samples: 3

**Called by:**
- `reduceEvent` (3)

### `test`
`[native code]` | Self: 0.0% (3.7ms) | Total: 0.0% (4.9ms) | Samples: 3

**Called by:**
- `lex` (1)
- `isPullRequestCommand` (1)
- `laneNotice` (1)
- `simpleCommands` (1)

**Calls:**
- `/(?:^\|\s)\u00B7\s*turn\s+\d+\s*,\s*[\w -]+(?::[^\n]*)?$/i` (1)

### `endAssistantSegment`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (3.7ms) | Total: 0.0% (3.7ms) | Samples: 3

**Called by:**
- `pauseAssistantSegment` (2)
- `reduceEvent` (1)

### `headsOwnTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (3.7ms) | Total: 0.0% (3.7ms) | Samples: 3

**Called by:**
- `shapeTurn` (3)

### `isWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts` | Self: 0.0% (3.7ms) | Total: 0.0% (3.7ms) | Samples: 1

**Called by:**
- `liveWrapUp` (1)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:267` | Self: 0.0% (3.7ms) | Total: 0.0% (3.7ms) | Samples: 3

**Called by:**
- `reduceEvent` (3)

### `exec`
`[native code]` | Self: 0.0% (3.7ms) | Total: 0.0% (4.9ms) | Samples: 3

**Called by:**
- `namedFirst` (2)
- `afterHead` (2)

**Calls:**
- `/^\[([^\]\n]{1,64})\]\s+(\S[\s\S]*)$/` (1)

### `backgroundEnds`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts` | Self: 0.0% (3.7ms) | Total: 0.0% (3.7ms) | Samples: 2

**Called by:**
- `longRun` (2)

### `isTakeaway`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4990` | Self: 0.0% (3.6ms) | Total: 0.0% (3.6ms) | Samples: 3

**Called by:**
- `answerAt` (2)
- `repliesIn` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11998` | Self: 0.0% (3.6ms) | Total: 0.0% (5.7ms) | Samples: 3

**Called by:**
- `emit` (5)

**Calls:**
- `copyDataProperties` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2935` | Self: 0.0% (3.6ms) | Total: 0.0% (6.5ms) | Samples: 3

**Called by:**
- `shapedTurn` (4)
- `notedLiveShape` (2)

**Calls:**
- `copyDataProperties` (3)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:207` | Self: 0.0% (3.6ms) | Total: 0.0% (6.1ms) | Samples: 3

**Called by:**
- `reduceEvent` (5)

**Calls:**
- `copyDataProperties` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11999` | Self: 0.0% (3.6ms) | Total: 0.0% (6.5ms) | Samples: 3

**Called by:**
- `emit` (6)

**Calls:**
- `copyDataProperties` (3)

### `ownsSlot`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:384` | Self: 0.0% (3.6ms) | Total: 0.0% (3.6ms) | Samples: 3

**Called by:**
- `keepOrdered` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10969` | Self: 0.0% (3.6ms) | Total: 0.0% (3.6ms) | Samples: 3

**Called by:**
- `reduce` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:650` | Self: 0.0% (3.6ms) | Total: 1.4% (264.6ms) | Samples: 3

**Called by:**
- `advance` (238)

**Calls:**
- `retainVisibleReplies` (62)
- `retainVisibleReplies` (23)
- `retainVisibleReplies` (22)
- `retainVisibleReplies` (19)
- `retainVisibleReplies` (18)
- `retainVisibleReplies` (17)
- `retainVisibleReplies` (14)
- `retainVisibleReplies` (10)
- `retainVisibleReplies` (10)
- `retainVisibleReplies` (8)
- `retainVisibleReplies` (8)
- `retainVisibleReplies` (7)
- `retainVisibleReplies` (7)
- `retainVisibleReplies` (5)
- `retainVisibleReplies` (3)
- `retainVisibleReplies` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10958` | Self: 0.0% (3.6ms) | Total: 0.0% (3.6ms) | Samples: 3

**Called by:**
- `reduce` (3)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1398` | Self: 0.0% (3.5ms) | Total: 0.0% (3.5ms) | Samples: 3

**Called by:**
- `turnViewFrom` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10890` | Self: 0.0% (3.5ms) | Total: 0.0% (3.5ms) | Samples: 3

**Called by:**
- `reduce` (3)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11951` | Self: 0.0% (3.5ms) | Total: 0.0% (12.1ms) | Samples: 3

**Called by:**
- `emit` (11)

**Calls:**
- `copyDataProperties` (8)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts` | Self: 0.0% (3.5ms) | Total: 0.0% (3.5ms) | Samples: 3

**Called by:**
- `filter` (3)

### `unsentTaken`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:13269` | Self: 0.0% (3.5ms) | Total: 0.0% (7.6ms) | Samples: 3

**Called by:**
- `reduceEvent` (7)

**Calls:**
- `promptRecorded` (2)
- `promptRecorded` (1)
- `promptRecorded` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3641` | Self: 0.0% (3.5ms) | Total: 0.0% (4.6ms) | Samples: 3

**Called by:**
- `notedLiveShape` (4)

**Calls:**
- `liveTurn` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2549` | Self: 0.0% (3.5ms) | Total: 0.0% (5.9ms) | Samples: 3

**Called by:**
- `notedLiveShape` (3)
- `shapedTurn` (2)

**Calls:**
- `some` (2)

### `codexRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4938` | Self: 0.0% (3.5ms) | Total: 0.0% (3.5ms) | Samples: 3

**Called by:**
- `shapeAs` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1011` | Self: 0.0% (3.5ms) | Total: 0.0% (3.5ms) | Samples: 3

**Called by:**
- `advance` (3)

### `reduceRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:428` | Self: 0.0% (3.5ms) | Total: 0.0% (3.5ms) | Samples: 3

**Called by:**
- `reduce` (3)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11733` | Self: 0.0% (3.5ms) | Total: 0.0% (3.5ms) | Samples: 3

**Called by:**
- `emitNow` (3)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:502` | Self: 0.0% (3.5ms) | Total: 0.0% (9.1ms) | Samples: 3

**Called by:**
- `turnViewFrom` (7)

**Calls:**
- `max` (4)

### `/(?:^\|[_./:\s])(?:html_)?render(?:\s*\([^)]*\))?$/i`
`[native code]` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `readCall` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10943` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `reduce` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10879` | Self: 0.0% (3.4ms) | Total: 0.0% (11.3ms) | Samples: 3

**Called by:**
- `reduce` (10)

**Calls:**
- `landSteer` (7)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3016` | Self: 0.0% (3.4ms) | Total: 0.0% (6.7ms) | Samples: 3

**Called by:**
- `shapedTurn` (6)

**Calls:**
- `endedTail` (2)
- `endedTail` (1)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:846` | Self: 0.0% (3.4ms) | Total: 0.0% (9.1ms) | Samples: 3

**Called by:**
- `(module)` (8)

**Calls:**
- `started` (1)
- `prompt` (1)
- `prompt` (1)
- `record` (1)
- `prompt` (1)

### `compactPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4454` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `headsOwnTurn` (2)
- `codexLiveTurn` (1)

### `keepsOwnRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4648` | Self: 0.0% (3.4ms) | Total: 0.0% (5.6ms) | Samples: 3

**Called by:**
- `(anonymous)` (5)

**Calls:**
- `isEditTool` (2)

### `firstDateUnchanged`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `turnViewFrom` (3)

### ````/\?\|```\|~~~\|\n\s*\n\|^\s*(?:[-*+]\|\d+[.)])\s\|\]\(\|https?:\/\//m````
`[native code]` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `isTakeaway` (3)

### `spanTimes`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:84` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `wallSpan` (2)
- `turnWork` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1389` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `turnViewFrom` (3)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:258` | Self: 0.0% (3.4ms) | Total: 0.3% (69.4ms) | Samples: 3

**Called by:**
- `(anonymous)` (41)
- `shapedTurn` (20)

**Calls:**
- `messageRunFoldLook` (58)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `reduce` (3)

### `unwrap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:157` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `runIn` (3)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3917` | Self: 0.0% (3.4ms) | Total: 0.1% (21.4ms) | Samples: 3

**Called by:**
- `shapeLiveTurn` (19)

**Calls:**
- `lineCall` (10)
- `lineCall` (4)
- `lineCall` (1)
- `lineCall` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3012` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `shapedTurn` (2)
- `notedLiveShape` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2992` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `notedLiveShape` (2)
- `shapedTurn` (1)

### `ownSteerIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4015` | Self: 0.0% (3.3ms) | Total: 0.0% (5.5ms) | Samples: 3

**Called by:**
- `livesUnderHeader` (5)

**Calls:**
- `isVisiblyEmptyMessage` (2)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:963` | Self: 0.0% (3.3ms) | Total: 0.0% (4.3ms) | Samples: 3

**Called by:**
- `advance` (4)

**Calls:**
- `copyDataProperties` (1)

### `shellCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:7` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `pullRequestSourceCommand` (3)

### `/(^\|[ \t;&\|])#.*$/gm`
`[native code]` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `callText` (3)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:319` | Self: 0.0% (3.3ms) | Total: 0.0% (4.6ms) | Samples: 3

**Called by:**
- `endAssistantSegment` (3)
- `reduceEvent` (1)

**Calls:**
- `set` (1)

### `commandSaid`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/commandActions.ts:1283` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `codexLiveTurn` (1)
- `liveWait` (1)
- `liveWait` (1)

### `turnCopyParts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:42` | Self: 0.0% (3.3ms) | Total: 0.0% (4.4ms) | Samples: 3

**Called by:**
- `shapeTurn` (4)

**Calls:**
- `push` (1)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4548` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `codexLiveTurn` (3)

### `harnessIntoStretches`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2185` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `shapedTurn` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:769` | Self: 0.0% (3.3ms) | Total: 0.5% (92.4ms) | Samples: 3

**Called by:**
- `advance` (84)

**Calls:**
- `turnArms` (71)
- `turnArms` (3)
- `turnArms` (3)
- `turnArms` (3)
- `turnArms` (1)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:508` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `turnViewFrom` (3)

### `liveWait`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4624` | Self: 0.0% (3.3ms) | Total: 0.0% (9.7ms) | Samples: 3

**Called by:**
- `codexLiveTurn` (9)

**Calls:**
- `some` (6)

### `turnChangedFiles`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:366` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `shapeTurn` (3)

### `(module)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/scripts/measure/chat-sim-step-cost.ts:22` | Self: 0.0% (3.3ms) | Total: 97.5% (17.56s) | Samples: 3

**Calls:**
- `advance` (7786)
- `advance` (4321)
- `advance` (3366)
- `advance` (143)
- `advance` (19)
- `advance` (11)
- `advance` (6)
- `advance` (4)
- `advance` (1)
- `advance` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:724` | Self: 0.0% (3.3ms) | Total: 0.9% (168.6ms) | Samples: 3

**Called by:**
- `advance` (139)

**Calls:**
- `slice` (136)

### `/[.!?](?:\s+\|$)/`
`[native code]` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `isWorkNarration` (2)
- `split` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:831` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `advance` (3)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:393` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `reduceEvent` (3)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:331` | Self: 0.0% (3.3ms) | Total: 48.5% (8.73s) | Samples: 3

**Called by:**
- `(module)` (7786)

**Calls:**
- `turnViewFrom` (2163)
- `turnViewFrom` (1449)
- `turnViewFrom` (1041)
- `turnViewFrom` (467)
- `turnViewFrom` (418)
- `turnViewFrom` (382)
- `turnViewFrom` (351)
- `turnViewFrom` (308)
- `turnViewFrom` (238)
- `turnViewFrom` (163)
- `turnViewFrom` (139)
- `turnViewFrom` (130)
- `turnViewFrom` (91)
- `turnViewFrom` (84)
- `turnViewFrom` (28)
- `turnViewFrom` (28)
- `turnViewFrom` (27)
- `turnViewFrom` (26)
- `turnViewFrom` (26)
- `turnViewFrom` (25)
- `turnViewFrom` (24)
- `turnViewFrom` (14)
- `turnViewFrom` (11)
- `turnViewFrom` (11)
- `turnViewFrom` (10)
- `turnViewFrom` (10)
- `turnViewFrom` (10)
- `turnViewFrom` (9)
- `turnViewFrom` (8)
- `turnViewFrom` (8)
- `turnViewFrom` (8)
- `turnViewFrom` (7)
- `turnViewFrom` (6)
- `turnViewFrom` (5)
- `turnViewFrom` (5)
- `turnViewFrom` (5)
- `turnViewFrom` (5)
- `turnViewFrom` (4)
- `turnViewFrom` (4)
- `turnViewFrom` (3)
- `turnViewFrom` (3)
- `turnViewFrom` (3)
- `turnViewFrom` (3)
- `turnViewFrom` (3)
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

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3908` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `shapeLiveTurn` (3)

### `settleNextSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `turnViewFrom` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10836` | Self: 0.0% (3.2ms) | Total: 0.0% (4.2ms) | Samples: 3

**Called by:**
- `reduce` (4)

**Calls:**
- `replySegment` (1)

### `codexRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4935` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `shapeAs` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10694` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `reduce` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10891` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `reduce` (3)

### `steeredAsk`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2039` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `shapeTurn` (3)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2577` | Self: 0.0% (3.2ms) | Total: 0.0% (4.2ms) | Samples: 3

**Called by:**
- `shapedTurn` (2)
- `notedLiveShape` (2)

**Calls:**
- `every` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2282` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `shapedTurn` (3)

### `turnFoldStyle`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `turnArms` (2)
- `steeredLiveTurn` (1)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:375` | Self: 0.0% (3.2ms) | Total: 0.5% (102.9ms) | Samples: 3

**Called by:**
- `runIn` (94)

**Calls:**
- `lex` (36)
- `lex` (24)
- `lex` (9)
- `lex` (8)
- `lex` (5)
- `lex` (5)
- `lex` (4)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:871` | Self: 0.0% (3.2ms) | Total: 0.0% (5.5ms) | Samples: 3

**Called by:**
- `advance` (5)

**Calls:**
- `idleCompactingLine` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2724` | Self: 0.0% (3.2ms) | Total: 0.0% (5.6ms) | Samples: 3

**Called by:**
- `shapedTurn` (3)
- `notedLiveShape` (2)

**Calls:**
- `copyDataProperties` (2)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:309` | Self: 0.0% (3.2ms) | Total: 0.0% (4.3ms) | Samples: 3

**Called by:**
- `cachedToolFindings` (4)

**Calls:**
- `matchAll` (1)

### `shapeLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `liveTurn` (3)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3991` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `shapeLiveTurn` (3)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `reduceEvent` (3)

### `noteChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:469` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `set` (3)

### `repliesIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2067` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `shapeTurn` (3)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:332` | Self: 0.0% (3.2ms) | Total: 0.8% (160.7ms) | Samples: 3

**Called by:**
- `(module)` (143)

**Calls:**
- `withSubagentLines` (139)
- `withSubagentLines` (1)

### `isPullRequestCommand`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:149` | Self: 0.0% (3.2ms) | Total: 0.0% (6.9ms) | Samples: 3

**Called by:**
- `(anonymous)` (6)

**Calls:**
- `test` (1)
- `includes` (1)
- `/^[A-Za-z_]\w*=/` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3935` | Self: 0.0% (3.2ms) | Total: 0.2% (37.2ms) | Samples: 3

**Called by:**
- `shapeLiveTurn` (33)

**Calls:**
- `turnClock` (9)
- `turnClock` (9)
- `turnClock` (7)
- `turnClock` (2)
- `turnClock` (2)
- `turnClock` (1)

### `wallSpan`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:166` | Self: 0.0% (3.2ms) | Total: 0.0% (6.5ms) | Samples: 3

**Called by:**
- `turnClock` (6)

**Calls:**
- `spanTimes` (2)
- `spanTimes` (1)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:98` | Self: 0.0% (3.2ms) | Total: 0.0% (15.0ms) | Samples: 3

**Called by:**
- `offersShown` (8)
- `turnArms` (2)
- `turnArms` (1)
- `turnViewFrom` (1)
- `umbrellaSteers` (1)
- `foldsInOrder` (1)

**Calls:**
- `storedOverrides` (9)
- `storedOverrides` (2)

### `foldBackgroundTurns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts:180` | Self: 0.0% (3.1ms) | Total: 0.0% (5.4ms) | Samples: 3

**Called by:**
- `shapedTurn` (5)

**Calls:**
- `some` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12016` | Self: 0.0% (3.1ms) | Total: 0.0% (7.3ms) | Samples: 3

**Called by:**
- `emit` (7)

**Calls:**
- `copyDataProperties` (4)

### `prevDrawnRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2889` | Self: 0.0% (3.1ms) | Total: 0.0% (11.7ms) | Samples: 3

**Called by:**
- `layoutConversation` (7)
- `layoutConversation` (3)
- `layoutConversation` (1)

**Calls:**
- `drawsNothing` (5)
- `hidesEveryCall` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10874` | Self: 0.0% (3.1ms) | Total: 0.0% (5.6ms) | Samples: 3

**Called by:**
- `reduce` (5)

**Calls:**
- `get` (2)

### `translatorFor`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/i18n.ts:165` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `liveShellLabel` (3)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:559` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `reduceEvent` (3)

### `textFromContent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `reduceEvent` (2)
- `map` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2494` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `shapedTurn` (2)
- `notedLiveShape` (1)

### `shapeLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3788` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `liveTurn` (3)

### `markBackgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11154` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4570` | Self: 0.0% (3.1ms) | Total: 0.0% (17.1ms) | Samples: 3

**Called by:**
- `codexLiveTurn` (14)
- `codexLiveTurn` (1)

**Calls:**
- `note` (12)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:877` | Self: 0.0% (3.1ms) | Total: 0.0% (9.3ms) | Samples: 3

**Called by:**
- `advance` (9)

**Calls:**
- `bareWorked` (5)
- `bareWorked` (1)

### `rowGapLook`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:288` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `workedHeadGap` (3)

### `cliHost`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:295` | Self: 0.0% (3.0ms) | Total: 0.0% (3.0ms) | Samples: 3

**Called by:**
- `reduceEvent` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:999` | Self: 0.0% (3.0ms) | Total: 0.0% (3.0ms) | Samples: 3

**Called by:**
- `advance` (3)

### `githubConnectNeed`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/githubConnect.ts:184` | Self: 0.0% (3.0ms) | Total: 0.0% (3.0ms) | Samples: 3

**Called by:**
- `shapeTurn` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10974` | Self: 0.0% (3.0ms) | Total: 0.0% (3.0ms) | Samples: 3

**Called by:**
- `reduce` (3)

### `/^(?:(?:let me\|i['\u2019]ll\|i will) (?:check\|read\|look\|inspect\|search\|run\|test\|review\|verify\|wait)\|(?:i['\u2019]m \|i am )?(?:checking\|reading\|looking\|inspecting\|searching\|running\|testing\|reviewing\|verifying\|waiting))\b/i`
`[native code]` | Self: 0.0% (3.0ms) | Total: 0.0% (3.0ms) | Samples: 3

**Called by:**
- `(anonymous)` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10944` | Self: 0.0% (3.0ms) | Total: 0.0% (4.3ms) | Samples: 3

**Called by:**
- `reduce` (4)

**Calls:**
- `get` (1)

### `turnStopCause`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (3.0ms) | Total: 0.0% (3.0ms) | Samples: 3

**Called by:**
- `reduceEvent` (3)

### `lastWalkthrough`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/walkthroughModel.ts:156` | Self: 0.0% (3.0ms) | Total: 0.0% (3.0ms) | Samples: 3

**Called by:**
- `shapeTurn` (3)

### `harnessIntoStretches`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (3.0ms) | Total: 0.0% (3.0ms) | Samples: 3

**Called by:**
- `shapedTurn` (3)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4414` | Self: 0.0% (3.0ms) | Total: 0.0% (3.0ms) | Samples: 3

**Called by:**
- `advance` (3)

### `split`
`[native code]` | Self: 0.0% (2.9ms) | Total: 0.0% (4.1ms) | Samples: 3

**Called by:**
- `noticeBody` (1)
- `isTakeaway` (1)
- `isPullRequestCommand` (1)
- `isWorkNarration` (1)

**Calls:**
- `/[.!?](?:\s+\|$)/` (1)

### `steadyRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1610` | Self: 0.0% (2.9ms) | Total: 0.0% (2.9ms) | Samples: 3

**Called by:**
- `shapedTurn` (3)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12030` | Self: 0.0% (2.9ms) | Total: 0.0% (6.4ms) | Samples: 3

**Called by:**
- `emit` (6)

**Calls:**
- `copyDataProperties` (3)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:177` | Self: 0.0% (2.9ms) | Total: 0.0% (2.9ms) | Samples: 3

**Called by:**
- `turnViewFrom` (2)
- `withSubagentLines` (1)

### `settleNextSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1144` | Self: 0.0% (2.8ms) | Total: 0.0% (2.8ms) | Samples: 3

**Called by:**
- `turnViewFrom` (3)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:504` | Self: 0.0% (2.8ms) | Total: 0.0% (2.8ms) | Samples: 3

**Called by:**
- `some` (3)

### `deref`
`[native code]` | Self: 0.0% (2.5ms) | Total: 0.0% (2.5ms) | Samples: 2

**Called by:**
- `read` (2)

### `drawsNothing`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (2.5ms) | Total: 0.0% (2.5ms) | Samples: 2

**Called by:**
- `layoutConversation` (1)
- `layoutConversation` (1)

### `list`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:30` | Self: 0.0% (2.5ms) | Total: 0.0% (2.5ms) | Samples: 2

**Called by:**
- `shellCommands` (2)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:208` | Self: 0.0% (2.5ms) | Total: 0.0% (10.2ms) | Samples: 2

**Called by:**
- `reduceEvent` (9)

**Calls:**
- `imagesFromContent` (3)
- `imagesFromContent` (2)
- `imagesFromContent` (2)

### `runningCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (2.5ms) | Total: 0.0% (2.5ms) | Samples: 2

**Called by:**
- `lineCall` (2)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4361` | Self: 0.0% (2.5ms) | Total: 0.0% (2.5ms) | Samples: 2

**Called by:**
- `shapeLiveRows` (2)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:953` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `advance` (2)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3900` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `shapeLiveTurn` (2)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:365` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `set` (2)

### `has`
`[native code]` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `simpleCommands` (1)
- `unsentTaken` (1)

### `nextSeq`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:944` | Self: 0.0% (2.4ms) | Total: 1.2% (216.1ms) | Samples: 2

**Called by:**
- `sorted` (192)

**Calls:**
- `with` (150)
- `with` (21)
- `with` (11)
- `with` (6)
- `with` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2419` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `reduceEvent` (1)
- `endAssistantSegment` (1)

### `gridLength`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:5` | Self: 0.0% (2.4ms) | Total: 0.0% (4.5ms) | Samples: 2

**Called by:**
- `liveStepGap` (3)
- `layoutConversation` (1)

**Calls:**
- `find` (2)

### `freshLayoutArrays`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4075` | Self: 0.0% (2.4ms) | Total: 5.1% (919.4ms) | Samples: 2

**Called by:**
- `layoutConversation` (824)

**Calls:**
- `copyLayoutRows` (261)
- `copyLayoutRows` (253)
- `copyLayoutRows` (221)
- `copyLayoutRows` (86)
- `copyLayoutRows` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3968` | Self: 0.0% (2.4ms) | Total: 0.1% (24.2ms) | Samples: 2

**Called by:**
- `shapeLiveTurn` (21)

**Calls:**
- `copyDataProperties` (19)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4578` | Self: 0.0% (2.4ms) | Total: 0.0% (13.3ms) | Samples: 2

**Called by:**
- `codexLiveTurn` (12)

**Calls:**
- `note` (10)

### `runIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:127` | Self: 0.0% (2.4ms) | Total: 0.1% (21.5ms) | Samples: 2

**Called by:**
- `reduceRun` (15)
- `agentRun` (4)

**Calls:**
- `unwrap` (8)
- `unwrap` (4)
- `unwrap` (3)
- `withoutAssignments` (2)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11766` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `endAssistantSegment`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11609` | Self: 0.0% (2.4ms) | Total: 0.1% (23.4ms) | Samples: 2

**Called by:**
- `pauseAssistantSegment` (11)
- `reduceEvent` (10)

**Calls:**
- `set` (8)
- `cloneObject` (3)
- `set` (3)
- `set` (3)
- `set` (1)
- `set` (1)

### `keepsOwnRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `(anonymous)` (2)

### `mcpCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:43` | Self: 0.0% (2.4ms) | Total: 0.0% (11.6ms) | Samples: 2

**Called by:**
- `subsessionCall` (10)

**Calls:**
- `get` (8)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:322` | Self: 0.0% (2.3ms) | Total: 0.0% (4.6ms) | Samples: 2

**Called by:**
- `forEach` (4)

**Calls:**
- `update` (1)
- `copyDataProperties` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10434` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `reduce` (2)

### `compactionRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:621` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `settleCompactions` (2)

### `steerDialogueIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5063` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `shapeTurn` (2)

### `seekReplay`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:2242` | Self: 0.0% (2.3ms) | Total: 9.3% (1.69s) | Samples: 2

**Called by:**
- `advance` (1514)

**Calls:**
- `reduce` (1485)
- `reduce` (17)
- `reduce` (10)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2613` | Self: 0.0% (2.3ms) | Total: 0.0% (8.0ms) | Samples: 2

**Called by:**
- `shapedTurn` (5)
- `notedLiveShape` (2)

**Calls:**
- `experimentArm` (5)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10347` | Self: 0.0% (2.3ms) | Total: 0.0% (5.5ms) | Samples: 2

**Called by:**
- `reduce` (5)

**Calls:**
- `carryOpenCalls` (2)
- `carryOpenCalls` (1)

### `markBackgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11151` | Self: 0.0% (2.3ms) | Total: 0.0% (4.6ms) | Samples: 2

**Called by:**
- `reduceEvent` (4)

**Calls:**
- `backgroundCall` (1)
- `backgroundCall` (1)

### `toolEnd`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:505` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `tool` (2)

### `clearPlanScope`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/planScopeDriftStore.ts:75` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1403` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `openFolds`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11029` | Self: 0.0% (2.3ms) | Total: 0.1% (20.2ms) | Samples: 2

**Called by:**
- `reduce` (18)

**Calls:**
- `filter` (16)

### `workedHeadGapLook`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:261` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `workedHeadGap` (2)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4346` | Self: 0.0% (2.3ms) | Total: 0.0% (4.3ms) | Samples: 2

**Called by:**
- `shapeLiveRows` (4)

**Calls:**
- `sendingTo` (2)

### `shapeAs`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3942` | Self: 0.0% (2.3ms) | Total: 0.2% (52.4ms) | Samples: 2

**Called by:**
- `shapeLiveRows` (46)

**Calls:**
- `codexRuns` (28)
- `codexRuns` (4)
- `codexRuns` (4)
- `codexRuns` (3)
- `codexRuns` (3)
- `codexRuns` (1)
- `codexRuns` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:205` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `mergeThoughts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/thoughts.ts:39` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `onlyQuietThoughts` (2)

### `editsCard`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3382` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `shapeTurn` (2)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:850` | Self: 0.0% (2.3ms) | Total: 0.1% (20.2ms) | Samples: 2

**Called by:**
- `(module)` (19)

**Calls:**
- `tool` (10)
- `tool` (2)
- `tool` (2)
- `tool` (1)
- `tool` (1)
- `tool` (1)

### `(module)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/scripts/measure/chat-sim-step-cost.ts:21` | Self: 0.0% (2.2ms) | Total: 0.0% (3.2ms) | Samples: 2

**Calls:**
- `now` (1)

### `copyLayoutRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4086` | Self: 0.0% (2.2ms) | Total: 1.5% (285.5ms) | Samples: 2

**Called by:**
- `freshLayoutArrays` (253)

**Calls:**
- `set` (197)
- `subarray` (54)

### `citeBackground`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9479` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `renderedBody`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `promptOf` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11979` | Self: 0.0% (2.2ms) | Total: 0.0% (8.0ms) | Samples: 2

**Called by:**
- `emit` (7)

**Calls:**
- `copyDataProperties` (5)

### `idleCompactingLine`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `endedTail`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `shapeTurn` (2)

### `recordedPromptParts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/inlinePrompt.ts:181` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:954` | Self: 0.0% (2.2ms) | Total: 0.0% (3.2ms) | Samples: 2

**Called by:**
- `advance` (3)

**Calls:**
- `isFailed` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `filter` (2)

### `prefixFlatMap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:145` | Self: 0.0% (2.2ms) | Total: 0.0% (16.3ms) | Samples: 2

**Called by:**
- `read` (15)

**Calls:**
- `(anonymous)` (7)
- `(anonymous)` (4)
- `(anonymous)` (2)

### `shapeLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3799` | Self: 0.0% (2.2ms) | Total: 3.7% (674.5ms) | Samples: 2

**Called by:**
- `liveTurn` (604)

**Calls:**
- `shapeLiveRows` (330)
- `shapeLiveRows` (121)
- `shapeLiveRows` (33)
- `shapeLiveRows` (25)
- `shapeLiveRows` (22)
- `shapeLiveRows` (21)
- `shapeLiveRows` (19)
- `shapeLiveRows` (15)
- `shapeLiveRows` (3)
- `shapeLiveRows` (3)
- `shapeLiveRows` (3)
- `shapeLiveRows` (2)
- `shapeLiveRows` (2)
- `shapeLiveRows` (1)
- `shapeLiveRows` (1)
- `shapeLiveRows` (1)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:301` | Self: 0.0% (2.2ms) | Total: 0.0% (6.3ms) | Samples: 2

**Called by:**
- `cachedToolFindings` (6)

**Calls:**
- `matchAll` (4)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:936` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `advance` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11993` | Self: 0.0% (2.2ms) | Total: 0.0% (5.9ms) | Samples: 2

**Called by:**
- `emit` (5)

**Calls:**
- `copyDataProperties` (3)

### `hatSaysEnd`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:144` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `some` (2)

### `freshLayoutArrays`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `layoutConversation` (2)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:982` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `advance` (2)

### `appendLaneNotice`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:596` | Self: 0.0% (2.2ms) | Total: 0.0% (7.8ms) | Samples: 2

**Called by:**
- `turnViewFrom` (7)

**Calls:**
- `noticeOf` (4)
- `noticeOf` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:202` | Self: 0.0% (2.2ms) | Total: 0.2% (37.5ms) | Samples: 2

**Called by:**
- `filter` (33)

**Calls:**
- `isPullRequestCommand` (13)
- `isPullRequestCommand` (6)
- `isPullRequestCommand` (6)
- `isPullRequestCommand` (4)
- `isPullRequestCommand` (1)
- `isPullRequestCommand` (1)

### `pullRequestSourceCommand`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:136` | Self: 0.0% (2.2ms) | Total: 0.6% (121.8ms) | Samples: 2

**Called by:**
- `toolFindings` (111)

**Calls:**
- `shellCommands` (60)
- `shellCommands` (21)
- `callText` (6)
- `shellCommands` (5)
- `callText` (5)
- `callText` (4)
- `callText` (4)
- `shellCommands` (3)
- `callText` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11960` | Self: 0.0% (2.2ms) | Total: 0.0% (3.2ms) | Samples: 2

**Called by:**
- `emit` (3)

**Calls:**
- `copyDataProperties` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3443` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `(anonymous)` (2)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4242` | Self: 0.0% (2.2ms) | Total: 0.0% (12.4ms) | Samples: 2

**Called by:**
- `advance` (10)

**Calls:**
- `MessagePlacement` (6)
- `MessagePlacement` (2)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:507` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4876` | Self: 0.0% (2.2ms) | Total: 0.2% (43.2ms) | Samples: 2

**Called by:**
- `shapeLiveRows` (40)

**Calls:**
- `latestRunSteps` (13)
- `latestRunSteps` (9)
- `latestRunSteps` (9)
- `latestRunSteps` (7)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:169` | Self: 0.0% (2.2ms) | Total: 0.0% (17.8ms) | Samples: 2

**Called by:**
- `(anonymous)` (13)
- `shapedTurn` (4)

**Calls:**
- `experimentArm` (9)
- `experimentArm` (4)
- `experimentArm` (1)
- `experimentArm` (1)

### `isBeforeFooter`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2741` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `keepsReplyRoom` (1)
- `footerEdge` (1)

### `ownerRecord`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:318` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `promptOf` (1)
- `fromAgent` (1)

### `transcriptLineRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:45` | Self: 0.0% (2.2ms) | Total: 0.0% (13.1ms) | Samples: 2

**Called by:**
- `layoutConversation` (12)

**Calls:**
- `rowAirLook` (10)

### `gridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1903` | Self: 0.0% (2.2ms) | Total: 0.0% (7.7ms) | Samples: 2

**Called by:**
- `layoutConversation` (7)

**Calls:**
- `opensBackgroundTurn` (5)

### `foldSegments`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1966` | Self: 0.0% (2.2ms) | Total: 0.2% (51.8ms) | Samples: 2

**Called by:**
- `shapeTurn` (45)

**Calls:**
- `answerAt` (41)
- `answerAt` (2)

### `record`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `prompt` (1)
- `(anonymous)` (1)

### `observeWorking`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10982` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `reduce` (2)

### `liveWait`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4632` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `codexLiveTurn` (2)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:199` | Self: 0.0% (2.2ms) | Total: 0.0% (6.8ms) | Samples: 2

**Called by:**
- `reduceEvent` (6)

**Calls:**
- `copyDataProperties` (4)

### `carryPrompts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11388` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `lex`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:499` | Self: 0.0% (2.2ms) | Total: 0.1% (25.1ms) | Samples: 2

**Called by:**
- `simpleCommands` (24)

**Calls:**
- `find` (22)

### `MessagePlacement`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:18` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `layoutConversation` (2)

### `RowSeq`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:31` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `with` (2)

### `performIteration`
`[native code]` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `turnChangedFiles` (1)
- `reduceEvent` (1)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:376` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `runIn` (2)

### `imagesFromContent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:299` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `mergeToolItem` (2)

### `stopSeesTurnOpen`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:446` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `incomingPrompt` (2)

### `shapeLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3796` | Self: 0.0% (2.1ms) | Total: 0.0% (16.9ms) | Samples: 2

**Called by:**
- `liveTurn` (12)

**Calls:**
- `liveWrapUp` (8)
- `liveWrapUp` (1)
- `liveWrapUp` (1)

### `earlierRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4848` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `liveFoldHidesWork` (2)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:504` | Self: 0.0% (2.1ms) | Total: 0.0% (10.8ms) | Samples: 2

**Called by:**
- `turnViewFrom` (10)

**Calls:**
- `some` (8)

### `promptAuthor`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/multiplayer/participants.ts` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:97` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `foldBackgroundRuns` (1)
- `shapeLiveRows` (1)

### `turnClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4206` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `shapeLiveRows` (2)

### `afterSends`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4495` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `cutLongRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/runParts.ts` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `lateSteersLast`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1823` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12035` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `emit` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10739` | Self: 0.0% (2.1ms) | Total: 0.0% (8.4ms) | Samples: 2

**Called by:**
- `reduce` (8)

**Calls:**
- `turnTotals` (3)
- `turnTotals` (3)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `emitNow` (2)

### `parseJSON`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:584` | Self: 0.0% (2.1ms) | Total: 0.1% (35.1ms) | Samples: 2

**Called by:**
- `readMcpCall` (32)

**Calls:**
- `parse` (30)

### `staysOut`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3403` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `out` (2)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4319` | Self: 0.0% (2.1ms) | Total: 0.0% (4.4ms) | Samples: 2

**Called by:**
- `advance` (4)

**Calls:**
- `hidesEveryCall` (1)
- `drawsNothing` (1)

### `dropOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:605` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `delete` (2)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:909` | Self: 0.0% (2.1ms) | Total: 0.0% (3.3ms) | Samples: 2

**Called by:**
- `emitNow` (3)

**Calls:**
- `inOrder` (1)

### `stringValue`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:6` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `callDescription` (2)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:303` | Self: 0.0% (2.1ms) | Total: 0.0% (9.9ms) | Samples: 2

**Called by:**
- `cachedToolFindings` (9)

**Calls:**
- `/(?<![\w/.:#-])([\w-][\w.-]*)\/([\w.-]+)#(\d+)\b/g` (5)
- `next` (1)
- `matchAll` (1)

### `isAnswer`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1781` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `isReply` (2)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:723` | Self: 0.0% (2.1ms) | Total: 2.8% (517.7ms) | Samples: 2

**Called by:**
- `advance` (467)

**Calls:**
- `slice` (465)

### `foldedBackgroundIds`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10992` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `reduce` (2)

### `withoutWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:171` | Self: 0.0% (2.1ms) | Total: 0.0% (7.8ms) | Samples: 2

**Called by:**
- `shapeTurn` (7)

**Calls:**
- `some` (5)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:919` | Self: 0.0% (2.1ms) | Total: 0.5% (90.6ms) | Samples: 2

**Called by:**
- `emitNow` (79)

**Calls:**
- `noteKeptPrefix` (31)
- `noteKeptPrefix` (15)
- `noteKeptPrefix` (12)
- `noteKeptPrefix` (10)
- `noteKeptPrefix` (6)
- `noteKeptPrefix` (2)
- `noteKeptPrefix` (1)

### `isTodoToolCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/hiddenTools.ts` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `stopRunning`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:827` | Self: 0.0% (2.1ms) | Total: 0.0% (3.4ms) | Samples: 2

**Called by:**
- `reduceEvent` (3)

**Calls:**
- `values` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4206` | Self: 0.0% (2.1ms) | Total: 0.0% (3.4ms) | Samples: 2

**Called by:**
- `advance` (3)

**Calls:**
- `drawsNothing` (1)

### `foldTailTurns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3042` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `shapeTurn` (2)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `shapeLiveRows` (2)

### `shownAgentNames`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1997` | Self: 0.0% (2.1ms) | Total: 0.0% (6.3ms) | Samples: 2

**Called by:**
- `shapeTurn` (6)

**Calls:**
- `flatIntoArrayWithCallback` (2)
- `flatMap` (2)

### `incomingPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:352` | Self: 0.0% (2.1ms) | Total: 0.0% (5.5ms) | Samples: 2

**Called by:**
- `reduceEvent` (5)

**Calls:**
- `fromAgent` (1)
- `fromAgent` (1)
- `fromAgent` (1)

### `noteReplace`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `emitNow` (1)
- `markAgentProgressSource` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:974` | Self: 0.0% (2.1ms) | Total: 0.1% (30.7ms) | Samples: 2

**Called by:**
- `advance` (28)

**Calls:**
- `settleNextSteps` (11)
- `settleNextSteps` (4)
- `settleNextSteps` (3)
- `settleNextSteps` (3)
- `settleNextSteps` (2)
- `settleNextSteps` (1)
- `settleNextSteps` (1)
- `settleNextSteps` (1)

### `storedOverrides`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `experimentArm` (2)

### `settleCompactions`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1453` | Self: 0.0% (2.0ms) | Total: 0.1% (24.3ms) | Samples: 2

**Called by:**
- `turnViewFrom` (22)

**Calls:**
- `answeringPerson` (8)
- `harnessIntoStretches` (3)
- `harnessIntoStretches` (3)
- `harnessIntoStretches` (3)
- `answeringPerson` (1)
- `harnessIntoStretches` (1)
- `answeringPerson` (1)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:353` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `set` (2)

### `readMember`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:71` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `member` (2)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:192` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `turnViewFrom` (1)
- `withSubagentLines` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2887` | Self: 0.0% (2.0ms) | Total: 0.0% (3.1ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)
- `notedLiveShape` (1)

**Calls:**
- `isFailed` (1)

### `sessionEntryList`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `emitNow` (2)

### `/(?<=\s)/`
`[native code]` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `chunked` (2)

### `splice`
`[native code]` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `backgroundEnds` (2)

### `autoResumeAttempt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/autoResumeStatus.ts:15` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:207` | Self: 0.0% (2.0ms) | Total: 0.3% (60.0ms) | Samples: 2

**Called by:**
- `withSubagentLines` (34)
- `turnViewFrom` (20)

**Calls:**
- `prefixFlatMap` (18)
- `prefixFlatMap` (16)
- `prefixFlatMap` (15)
- `prefixFlatMap` (1)
- `prefixFlatMap` (1)
- `prefixFlatMap` (1)

### `textFromContent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:288` | Self: 0.0% (2.0ms) | Total: 0.0% (6.2ms) | Samples: 2

**Called by:**
- `reduceEvent` (6)

**Calls:**
- `map` (4)

### `isCompletedPlumbingTool`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/hiddenTools.ts` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `(anonymous)` (2)

### `shellCommand`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `mergeToolItem` (2)

### `nextSeq`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:945` | Self: 0.0% (2.0ms) | Total: 0.5% (91.0ms) | Samples: 2

**Called by:**
- `sorted` (80)

**Calls:**
- `withTail` (61)
- `withTail` (11)
- `withTail` (5)
- `withTail` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2714` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `shapedTurn` (1)
- `notedLiveShape` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:952` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `advance` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10945` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `reduce` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12038` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `emit` (2)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:204` | Self: 0.0% (2.0ms) | Total: 0.0% (4.2ms) | Samples: 2

**Called by:**
- `cachedToolFindings` (4)

**Calls:**
- `filter` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10995` | Self: 0.0% (2.0ms) | Total: 0.0% (5.8ms) | Samples: 2

**Called by:**
- `reduce` (5)

**Calls:**
- `holdEdit` (3)

### `isAnswer`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `turnViewFrom` (1)
- `isReply` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2574` | Self: 0.0% (2.0ms) | Total: 0.1% (27.8ms) | Samples: 2

**Called by:**
- `shapedTurn` (15)
- `notedLiveShape` (11)

**Calls:**
- `flatMap` (8)
- `flatIntoArrayWithCallback` (7)
- `filter` (6)
- `push` (3)

### `textFromContent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:284` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:332` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `isEditCard`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2770` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `rowGridMark` (2)

### `reduceAgentPair`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentPairs.ts` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10447` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `reduce` (2)

### `steps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4908` | Self: 0.0% (2.0ms) | Total: 0.0% (14.2ms) | Samples: 2

**Called by:**
- `latestRunSteps` (13)

**Calls:**
- `filter` (11)

### `lex`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:513` | Self: 0.0% (2.0ms) | Total: 0.2% (39.8ms) | Samples: 2

**Called by:**
- `simpleCommands` (36)

**Calls:**
- `readWord` (18)
- `readWord` (13)
- `readWord` (1)
- `readWord` (1)
- `readWord` (1)

### `isLiveStep`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `rowGridMark` (1)
- `rowEdge` (1)

### `markOneRowChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowChanges.ts:29` | Self: 0.0% (2.0ms) | Total: 0.0% (3.2ms) | Samples: 2

**Called by:**
- `sorted` (3)

**Calls:**
- `serialOf` (1)

### `withoutAssignments`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:139` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `runIn` (2)

### `markBackgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11162` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `promptRecorded`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/handedBack.ts:28` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `unsentTaken` (2)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11748` | Self: 0.0% (1.9ms) | Total: 0.0% (3.1ms) | Samples: 2

**Called by:**
- `emitNow` (3)

**Calls:**
- `copyDataProperties` (1)

### `(anonymous)`
`/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/cjs/react.development.js:1000` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 1

**Called by:**
- `(module)` (1)

### `readMember`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `member` (2)

### `translatorFor`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/i18n.ts` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `liveShellLabel` (2)

### `turnClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4218` | Self: 0.0% (1.9ms) | Total: 0.0% (9.4ms) | Samples: 2

**Called by:**
- `shapeTurn` (8)
- `shapeLiveRows` (1)

**Calls:**
- `wallSpan` (6)
- `wallSpan` (1)

### `foldedWithoutWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11035` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `reduce` (1)
- `pageShown` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2522` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `shapedTurn` (1)
- `notedLiveShape` (1)

### `steadyRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1609` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:551` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `step`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/permissions/cardHeight.ts` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 1

**Called by:**
- `(module)` (1)

### `mix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3340` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `workKey` (1)
- `workKey` (1)

### `imagesFromContent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:298` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `mergeToolItem` (2)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1463` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `rowMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:239` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 1

**Called by:**
- `noticeUnderFooter` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2435` | Self: 0.0% (1.8ms) | Total: 0.4% (78.2ms) | Samples: 2

**Called by:**
- `notedLiveShape` (35)
- `shapedTurn` (34)

**Calls:**
- `foldSegments` (45)
- `foldSegments` (6)
- `foldSegments` (4)
- `foldSegments` (4)
- `map` (4)
- `foldSegments` (4)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:181` | Self: 0.0% (1.8ms) | Total: 0.0% (1.8ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2929` | Self: 0.0% (1.8ms) | Total: 0.0% (4.0ms) | Samples: 2

**Called by:**
- `notedLiveShape` (3)
- `shapedTurn` (1)

**Calls:**
- `copyDataProperties` (2)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3978` | Self: 0.0% (1.8ms) | Total: 0.0% (1.8ms) | Samples: 2

**Called by:**
- `shapeLiveTurn` (2)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:259` | Self: 0.0% (1.7ms) | Total: 0.0% (1.7ms) | Samples: 2

**Called by:**
- `shapedTurn` (1)
- `(anonymous)` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11994` | Self: 0.0% (1.7ms) | Total: 0.0% (1.7ms) | Samples: 1

**Called by:**
- `emit` (1)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:264` | Self: 0.0% (1.6ms) | Total: 0.0% (1.6ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `awaitsPermission`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/toolGroups.ts` | Self: 0.0% (1.5ms) | Total: 0.0% (1.5ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `readWord`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:525` | Self: 0.0% (1.4ms) | Total: 0.0% (1.4ms) | Samples: 1

**Called by:**
- `lex` (1)

### `namedIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `sentByPerson`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:518` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `turnClock` (1)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:333` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `(module)` (1)

### `backgroundTask`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:102` | Self: 0.0% (1.3ms) | Total: 0.0% (2.4ms) | Samples: 1

**Called by:**
- `reduceEvent` (2)

**Calls:**
- `copyDataProperties` (1)

### `incomingContext`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `noteNotRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:127` | Self: 0.0% (1.3ms) | Total: 0.0% (2.3ms) | Samples: 1

**Called by:**
- `reduceRun` (2)

**Calls:**
- `delete` (1)

### `startedTasks`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/taskLines.ts:22` | Self: 0.0% (1.2ms) | Total: 0.2% (52.3ms) | Samples: 1

**Called by:**
- `shapeTurn` (47)

**Calls:**
- `startOf` (46)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5009` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `filter` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:768` | Self: 0.0% (1.2ms) | Total: 0.1% (29.2ms) | Samples: 1

**Called by:**
- `advance` (26)

**Calls:**
- `experimentArm` (12)
- `experimentArm` (6)
- `experimentArm` (5)
- `experimentArm` (1)
- `experimentArm` (1)

### `prefixFlatMap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:133` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `read` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2830` | Self: 0.0% (1.2ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (2)

**Calls:**
- `push` (1)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:849` | Self: 0.0% (1.2ms) | Total: 0.0% (9.9ms) | Samples: 1

**Called by:**
- `(module)` (9)

**Calls:**
- `think` (8)

### `closeBatch`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11871` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `emit` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10884` | Self: 0.0% (1.2ms) | Total: 0.2% (41.9ms) | Samples: 1

**Called by:**
- `reduce` (37)

**Calls:**
- `set` (15)
- `set` (7)
- `set` (6)
- `set` (6)
- `set` (1)
- `set` (1)

### `values`
`[native code]` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `stopRunning` (1)

### `isBeforeFooter`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2740` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `footerEdge` (1)

### `codexRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4972` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeAs` (1)

### `/^\d+$/`
`[native code]` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `lex` (1)

### `retryTargetAt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:351` | Self: 0.0% (1.2ms) | Total: 0.0% (5.5ms) | Samples: 1

**Called by:**
- `turnViewFrom` (5)

**Calls:**
- `isRetryablePrompt` (4)

### `lastWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:149` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:171` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `some` (1)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9887` | Self: 0.0% (1.2ms) | Total: 0.0% (11.6ms) | Samples: 1

**Called by:**
- `seekReplay` (10)

**Calls:**
- `namedIn` (6)
- `namedIn` (1)
- `namedIn` (1)
- `namedIn` (1)

### `publishedSubagentViews`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:15991` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4246` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `advance` (1)

### `isReply`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `repliesIn` (1)

### `offerResult`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:59` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `/^[A-Za-z_]\w*=/`
`[native code]` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `isPullRequestCommand` (1)

### `steadyRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1620` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `runIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:126` | Self: 0.0% (1.2ms) | Total: 0.6% (118.7ms) | Samples: 1

**Called by:**
- `reduceRun` (76)
- `agentRun` (32)

**Calls:**
- `simpleCommands` (94)
- `simpleCommands` (5)
- `simpleCommands` (3)
- `simpleCommands` (2)
- `simpleCommands` (2)
- `simpleCommands` (1)

### `endsTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:877` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `createSimulation` (1)

### `harnessIntoStretches`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2187` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `footerEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2960` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `rowEdge` (1)

### `isReceivedLine`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2148` | Self: 0.0% (1.2ms) | Total: 0.0% (7.7ms) | Samples: 1

**Called by:**
- `isAgentPrompt` (7)

**Calls:**
- `isLineRow` (6)

### `lastWalkthrough`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/walkthroughModel.ts:159` | Self: 0.0% (1.2ms) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `shapeTurn` (2)

**Calls:**
- `toolWalkthrough` (1)

### `sessionUpdate`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/records.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:139` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `subsessionCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/subsessionCalls.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `startOf` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2989` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `notedLiveShape` (1)

### `endsDrawingRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `endedBackgroundTurns` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2610` | Self: 0.0% (1.2ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (2)

**Calls:**
- `receivedAgentMessages` (1)

### `workKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3350` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `openBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:270` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `lastWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:152` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `imagesFromContent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:307` | Self: 0.0% (1.2ms) | Total: 0.0% (3.5ms) | Samples: 1

**Called by:**
- `mergeToolItem` (3)

**Calls:**
- `visit` (1)
- `visit` (1)

### `agentKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/shared/agentKey.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `turnFoldStyle` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1496` | Self: 0.0% (1.2ms) | Total: 0.0% (3.4ms) | Samples: 1

**Called by:**
- `turnViewFrom` (3)

**Calls:**
- `endedBackgroundTurns` (1)
- `endedBackgroundTurns` (1)

### `isLiveThought`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `rowGridMark` (1)

### `markOneRowChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowChanges.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `sorted` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4873` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `some` (1)

### `carryOpenCalls`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9576` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4438` | Self: 0.0% (1.2ms) | Total: 0.0% (8.1ms) | Samples: 1

**Called by:**
- `advance` (7)

**Calls:**
- `finish` (6)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:281` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `out`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `get`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/shared/rowMemo.ts:25` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `shownQueue`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:13930` | Self: 0.0% (1.2ms) | Total: 0.0% (15.4ms) | Samples: 1

**Called by:**
- `emitNow` (14)

**Calls:**
- `offersShown` (13)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:202` | Self: 0.0% (1.2ms) | Total: 0.2% (40.7ms) | Samples: 1

**Called by:**
- `cachedToolFindings` (36)

**Calls:**
- `filter` (35)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10576` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `publishedSubagentViews`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `inOrder`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `sorted` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11925` | Self: 0.0% (1.2ms) | Total: 0.0% (11.5ms) | Samples: 1

**Called by:**
- `emit` (10)

**Calls:**
- `copyDataProperties` (9)

### `readWord`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:560` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `lex` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10700` | Self: 0.0% (1.2ms) | Total: 0.0% (5.7ms) | Samples: 1

**Called by:**
- `reduce` (5)

**Calls:**
- `resultTokenSplit` (1)
- `resultTokenSplit` (1)
- `resultTokenSplit` (1)
- `resultTokenSplit` (1)

### `fromAgent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:327` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `incomingPrompt` (1)

### `/(?:^\|\s)\u00B7\s*turn\s+\d+\s*,\s*[\w -]+(?::[^\n]*)?$/i`
`[native code]` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `test` (1)

### `settingArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/hostSettings.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `experimentArm` (1)

### `visit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `imagesFromContent` (1)

### `appendThought`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `turnCopyParts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:41` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `rowFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `pullRequestRowKey` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1406` | Self: 0.0% (1.2ms) | Total: 0.1% (19.5ms) | Samples: 1

**Called by:**
- `turnViewFrom` (17)

**Calls:**
- `filter` (16)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts:99` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `foldsInOrder` (1)

### `keptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:87` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `prefixFlatMap` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2781` | Self: 0.0% (1.2ms) | Total: 0.0% (17.2ms) | Samples: 1

**Called by:**
- `flatIntoArrayWithCallback` (16)

**Calls:**
- `renderRows` (15)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1969` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `map` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3937` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeLiveTurn` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3716` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `find` (1)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:615` | Self: 0.0% (1.2ms) | Total: 0.0% (3.5ms) | Samples: 1

**Called by:**
- `incomingPrompt` (3)

**Calls:**
- `renderedBody` (2)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11768` | Self: 0.0% (1.2ms) | Total: 0.0% (2.5ms) | Samples: 1

**Called by:**
- `emitNow` (2)

**Calls:**
- `copyDataProperties` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1505` | Self: 0.0% (1.2ms) | Total: 0.2% (53.9ms) | Samples: 1

**Called by:**
- `turnViewFrom` (48)

**Calls:**
- `foldMessageRuns` (20)
- `foldMessageRuns` (18)
- `foldMessageRuns` (7)
- `foldMessageRuns` (1)
- `foldMessageRuns` (1)

### `prefixFlatMap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:152` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `read` (1)

### `reduceRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:448` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `isVisiblyEmptyText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `isReply` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10492` | Self: 0.0% (1.2ms) | Total: 0.0% (4.7ms) | Samples: 1

**Called by:**
- `reduce` (4)

**Calls:**
- `copyDataProperties` (3)

### `prompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:148` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `longRun` (1)

### `appendThought`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:318` | Self: 0.0% (1.2ms) | Total: 0.0% (9.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (8)

**Calls:**
- `copyDataProperties` (7)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:701` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `advance` (1)

### `turnClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4211` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4571` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (1)

### `/^\[([^\]\n]{1,64})\]\s+(\S[\s\S]*)$/`
`[native code]` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `exec` (1)

### `tailMidTurnShown`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:8710` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `earlierRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4829` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `liveFoldHidesWork` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4322` | Self: 0.0% (1.2ms) | Total: 0.1% (20.6ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (19)

**Calls:**
- `assign` (11)
- `liveClock` (4)
- `liveClock` (1)
- `liveClock` (1)
- `liveClock` (1)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11718` | Self: 0.0% (1.2ms) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `emitNow` (2)

**Calls:**
- `readComposerStatus` (1)

### `withTail`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:67` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `nextSeq` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4371` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `resultTokenSplit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/tokenSplit.ts:83` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `backgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11182` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `markBackgroundCall` (1)

### `next`
`[native code]` | Self: 0.0% (1.2ms) | Total: 0.0% (2.3ms) | Samples: 1

**Called by:**
- `noteNotRun` (1)
- `toolFindings` (1)

**Calls:**
- `/(?<![\w/.:#-])([\w-][\w.-]*)\/([\w.-]+)#(\d+)\b/g` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2666` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `isRetryContinuation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/retryState.ts:189` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `pullRequestRowKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:452` | Self: 0.0% (1.1ms) | Total: 1.4% (259.8ms) | Samples: 1

**Called by:**
- `set` (236)

**Calls:**
- `rowFindings` (216)
- `replyFindings` (16)
- `rowFindings` (1)
- `rowFindings` (1)
- `replyFindings` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:5` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `find` (1)

### `markBackgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11170` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `copyLayoutRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4083` | Self: 0.0% (1.1ms) | Total: 0.5% (96.1ms) | Samples: 1

**Called by:**
- `freshLayoutArrays` (86)

**Calls:**
- `subarray` (58)
- `set` (27)

### `workKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeLiveTurn` (1)

### `settingsAskCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/githubConnect.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `githubConnectNeed` (1)

### `workKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3336` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `/^[A-Za-z_]\w*=$/`
`[native code]` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `personCameIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3458` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `supersededFooters` (1)

### `cachedToolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:356` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `activityFindings` (1)

### `/~resume-\d+$/`
`[native code]` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `promptRoot` (1)

### `githubConnectNeed`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/githubConnect.ts:186` | Self: 0.0% (1.1ms) | Total: 0.0% (3.5ms) | Samples: 1

**Called by:**
- `shapeTurn` (3)

**Calls:**
- `githubConnectCall` (1)
- `settingsAskCall` (1)

### `namedIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:870` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `replyFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `pullRequestRowKey` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2440` | Self: 0.0% (1.1ms) | Total: 0.1% (20.6ms) | Samples: 1

**Called by:**
- `shapedTurn` (15)
- `notedLiveShape` (4)

**Calls:**
- `turnClock` (8)
- `turnClock` (7)
- `turnClock` (2)
- `turnClock` (1)

### `liveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3602` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `notedLiveShape` (1)

### `incomingPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:366` | Self: 0.0% (1.1ms) | Total: 0.0% (17.5ms) | Samples: 1

**Called by:**
- `reduceEvent` (16)

**Calls:**
- `promptOf` (5)
- `promptOf` (3)
- `promptOf` (2)
- `promptOf` (2)
- `promptOf` (1)
- `promptOf` (1)
- `promptOf` (1)

### `withSender`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:389` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `repliesIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2066` | Self: 0.0% (1.1ms) | Total: 0.1% (25.6ms) | Samples: 1

**Called by:**
- `shapeTurn` (23)

**Calls:**
- `isTakeaway` (15)
- `isTakeaway` (2)
- `isTakeaway` (2)
- `isTakeaway` (1)
- `isReply` (1)
- `isReply` (1)

### `reduceLiveState`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9341` | Self: 0.0% (1.1ms) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (2)

**Calls:**
- `cloneObject` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10491` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `createSimulation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:254` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `(module)` (1)

### `isVisiblyEmptyText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:9` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `isVisiblyEmptyMessage` (1)

### `think`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `liveClock` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2694` | Self: 0.0% (1.1ms) | Total: 0.0% (5.2ms) | Samples: 1

**Called by:**
- `flatIntoArrayWithCallback` (5)

**Calls:**
- `filter` (4)

### `githubConnectCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/githubConnect.ts:149` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `githubConnectNeed` (1)

### `settleNextSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1115` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `flatIntoArray`
`[native code]` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `flatIntoArrayWithCallback` (1)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:253` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2908` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `liveWait`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4629` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10411` | Self: 0.0% (1.1ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `reduce` (2)

**Calls:**
- `answeredInChat` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2694` | Self: 0.0% (1.1ms) | Total: 0.0% (9.6ms) | Samples: 1

**Called by:**
- `shapedTurn` (6)
- `notedLiveShape` (3)

**Calls:**
- `flatMap` (7)
- `flatIntoArrayWithCallback` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2767` | Self: 0.0% (1.1ms) | Total: 0.0% (6.3ms) | Samples: 1

**Called by:**
- `flatIntoArrayWithCallback` (6)

**Calls:**
- `out` (4)
- `out` (1)

### `clearPlanScope`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/planScopeDriftStore.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `sentSteer`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4463` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `supersededFooters` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11965` | Self: 0.0% (1.1ms) | Total: 0.0% (4.8ms) | Samples: 1

**Called by:**
- `emit` (4)

**Calls:**
- `copyDataProperties` (2)
- `tailMidTurnShown` (1)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:377` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `runIn` (1)

### `headsOwnTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4459` | Self: 0.0% (1.1ms) | Total: 0.0% (3.4ms) | Samples: 1

**Called by:**
- `livesUnderHeader` (3)

**Calls:**
- `compactPrompt` (2)

### `isCacheCompaction`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/cacheCompaction.ts:13` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `markAgentProgressSource`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4191` | Self: 0.0% (1.1ms) | Total: 0.1% (26.6ms) | Samples: 1

**Called by:**
- `advance` (25)

**Calls:**
- `gridScale` (24)

### `backgroundTask`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:103` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `emit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11628` | Self: 0.0% (1.1ms) | Total: 17.0% (3.06s) | Samples: 1

**Called by:**
- `seekReplay` (2746)

**Calls:**
- `emitNow` (2193)
- `emitNow` (37)
- `emitNow` (22)
- `emitNow` (21)
- `emitNow` (19)
- `emitNow` (18)
- `emitNow` (17)
- `emitNow` (17)
- `emitNow` (17)
- `emitNow` (16)
- `emitNow` (16)
- `emitNow` (16)
- `emitNow` (15)
- `emitNow` (14)
- `emitNow` (13)
- `emitNow` (13)
- `emitNow` (12)
- `emitNow` (11)
- `emitNow` (11)
- `emitNow` (11)
- `emitNow` (11)
- `emitNow` (11)
- `emitNow` (10)
- `emitNow` (10)
- `emitNow` (10)
- `emitNow` (10)
- `emitNow` (10)
- `emitNow` (9)
- `emitNow` (9)
- `emitNow` (8)
- `emitNow` (8)
- `emitNow` (8)
- `emitNow` (8)
- `emitNow` (7)
- `emitNow` (7)
- `emitNow` (7)
- `emitNow` (7)
- `emitNow` (6)
- `emitNow` (6)
- `emitNow` (6)
- `emitNow` (6)
- `emitNow` (6)
- `emitNow` (5)
- `emitNow` (5)
- `emitNow` (5)
- `emitNow` (4)
- `emitNow` (4)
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
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)

### `isTakeaway`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4997` | Self: 0.0% (1.1ms) | Total: 0.0% (4.5ms) | Samples: 1

**Called by:**
- `answerAt` (2)
- `repliesIn` (2)

**Calls:**
- ````/\?\|```\|~~~\|\n\s*\n\|^\s*(?:[-*+]\|\d+[.)])\s\|\]\(\|https?:\/\//m```` (3)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4575` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4322` | Self: 0.0% (1.1ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `advance` (2)

**Calls:**
- `hidesEveryCall` (1)

### `notedLiveShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3673` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2428` | Self: 0.0% (1.1ms) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `shapedTurn` (2)

**Calls:**
- `foldsAsWork` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:981` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `advance` (1)

### `end`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:379` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `simpleCommands` (1)

### `fromAgent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `incomingPrompt` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2932` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `notedLiveShape` (1)

### `isEmptyFooter`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `bareWorked` (1)

### `afterSends`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4496` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `end`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:380` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `simpleCommands` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9950` | Self: 0.0% (1.1ms) | Total: 0.0% (4.6ms) | Samples: 1

**Called by:**
- `reduce` (4)

**Calls:**
- `clearPlanScope` (2)
- `clearPlanScope` (1)

### `turnClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4203` | Self: 0.0% (1.1ms) | Total: 0.0% (10.0ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (9)

**Calls:**
- `findIndex` (8)

### `resultTokenSplit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/tokenSplit.ts:77` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2310` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `resultTokenSplit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/tokenSplit.ts:75` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `liveWait`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4633` | Self: 0.0% (1.1ms) | Total: 0.0% (5.2ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (4)
- `codexLiveTurn` (1)

**Calls:**
- `liveShellLabel` (3)
- `commandSaid` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4337` | Self: 0.0% (1.1ms) | Total: 0.0% (5.4ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (5)

**Calls:**
- `liveShellLabel` (3)
- `commandSaid` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10059` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `HoverPrefetch`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/hoverPrefetch.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `steerDialogueIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5067` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `footerAfter`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2519` | Self: 0.0% (1.1ms) | Total: 0.0% (3.3ms) | Samples: 1

**Called by:**
- `shapedTurn` (2)
- `notedLiveShape` (1)

**Calls:**
- `experimentArm` (1)
- `experimentArm` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2663` | Self: 0.0% (1.1ms) | Total: 0.0% (4.8ms) | Samples: 1

**Called by:**
- `shapedTurn` (2)
- `notedLiveShape` (2)

**Calls:**
- `headsOwnTurn` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:998` | Self: 0.0% (1.1ms) | Total: 0.0% (11.3ms) | Samples: 1

**Called by:**
- `advance` (10)

**Calls:**
- `copyDataProperties` (9)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10808` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `usageStatsOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/usageStats.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `sameUsageStats` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10765` | Self: 0.0% (1.1ms) | Total: 0.0% (3.2ms) | Samples: 1

**Called by:**
- `reduce` (3)

**Calls:**
- `performIteration` (1)
- `find` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10478` | Self: 0.0% (1.1ms) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `reduce` (2)

**Calls:**
- `sentByChief` (1)

### `shows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4861` | Self: 0.0% (1.1ms) | Total: 0.0% (9.6ms) | Samples: 1

**Called by:**
- `liveFoldHidesWork` (8)
- `some` (1)

**Calls:**
- `hidesEveryCall` (8)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10877` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `offersShown`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/offer/offersShown.ts:19` | Self: 0.0% (1.1ms) | Total: 0.0% (15.3ms) | Samples: 1

**Called by:**
- `shownQueue` (13)
- `reduceEvent` (1)

**Calls:**
- `experimentArm` (8)
- `experimentArm` (4)
- `experimentArm` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3914` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeLiveTurn` (1)

### `visibleToolItems`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:21` | Self: 0.0% (1.1ms) | Total: 0.1% (33.7ms) | Samples: 1

**Called by:**
- `hidesEveryCall` (30)

**Calls:**
- `filter` (29)

### `tool`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:473` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `longRun` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:728` | Self: 0.0% (1.1ms) | Total: 0.0% (9.1ms) | Samples: 1

**Called by:**
- `advance` (8)

**Calls:**
- `filter` (7)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4195` | Self: 0.0% (1.1ms) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `advance` (2)

**Calls:**
- `transcriptGapScale` (1)

### `backgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11187` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `markBackgroundCall` (1)

### `lineCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4678` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2919` | Self: 0.0% (1.1ms) | Total: 0.0% (4.4ms) | Samples: 1

**Called by:**
- `shapedTurn` (2)
- `notedLiveShape` (2)

**Calls:**
- `cloneObject` (3)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2722` | Self: 0.0% (1.1ms) | Total: 0.0% (2.3ms) | Samples: 1

**Called by:**
- `shapedTurn` (2)

**Calls:**
- `copyDataProperties` (1)

### `createSimulation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `(module)` (1)

### `landSteer`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11435` | Self: 0.0% (1.1ms) | Total: 0.0% (4.3ms) | Samples: 1

**Called by:**
- `reduceEvent` (2)
- `reduceEvent` (2)

**Calls:**
- `filter` (3)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:195` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9901` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `drawsNoWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5151` | Self: 0.0% (1.1ms) | Total: 0.0% (10.2ms) | Samples: 1

**Called by:**
- `(anonymous)` (9)

**Calls:**
- `onlyQuietThoughts` (8)

### `incomingContext`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:8734` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10535` | Self: 0.0% (1.1ms) | Total: 0.0% (2.3ms) | Samples: 1

**Called by:**
- `reduce` (2)

**Calls:**
- `promptRoot` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10959` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:254` | Self: 0.0% (1.1ms) | Total: 0.0% (13.4ms) | Samples: 1

**Called by:**
- `reduceEvent` (12)

**Calls:**
- `startsSession` (10)
- `startsSession` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11903` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `emit` (1)

### `workKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3348` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `readWord`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:589` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `lex` (1)

### `codexRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4930` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeAs` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10471` | Self: 0.0% (1.1ms) | Total: 0.0% (15.2ms) | Samples: 1

**Called by:**
- `reduce` (14)

**Calls:**
- `set` (4)
- `set` (3)
- `set` (2)
- `set` (2)
- `set` (1)
- `set` (1)

### `steeredAsk`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `rowEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2947` | Self: 0.0% (1.1ms) | Total: 0.0% (5.2ms) | Samples: 1

**Called by:**
- `layoutConversation` (4)
- `layoutConversation` (1)

**Calls:**
- `isLiveStep` (3)
- `isLiveStep` (1)

### `activityFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:374` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `rowFindings` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2637` | Self: 0.0% (1.1ms) | Total: 0.0% (7.4ms) | Samples: 1

**Called by:**
- `shapedTurn` (6)
- `notedLiveShape` (1)

**Calls:**
- `shownAgentNames` (6)

### `turnWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:145` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `citeBackground`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9470` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `shapeLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3789` | Self: 0.0% (1.1ms) | Total: 0.0% (4.5ms) | Samples: 1

**Called by:**
- `liveTurn` (4)

**Calls:**
- `some` (3)

### `mixVersion`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:210` | Self: 0.0% (1.1ms) | Total: 0.0% (3.3ms) | Samples: 1

**Called by:**
- `reduceEvent` (3)

**Calls:**
- `copyDataProperties` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2571` | Self: 0.0% (1.1ms) | Total: 0.0% (15.4ms) | Samples: 1

**Called by:**
- `filter` (14)

**Calls:**
- `out` (10)
- `out` (2)
- `some` (1)

### `turnWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:135` | Self: 0.0% (1.1ms) | Total: 0.0% (3.3ms) | Samples: 1

**Called by:**
- `shapeTurn` (3)

**Calls:**
- `some` (2)

### `liveWait`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4641` | Self: 0.0% (1.1ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (2)

**Calls:**
- `commandSaid` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12034` | Self: 0.0% (1.1ms) | Total: 0.0% (2.3ms) | Samples: 1

**Called by:**
- `emit` (2)

**Calls:**
- `copyDataProperties` (1)

### `isTerminal`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1473` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceRun` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12021` | Self: 0.0% (1.1ms) | Total: 0.0% (3.1ms) | Samples: 1

**Called by:**
- `emit` (3)

**Calls:**
- `copyDataProperties` (2)

### `senderRecord`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/senderIdentity.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `withSender` (1)

### `trimPreparedRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4860` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `noteChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:462` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `delete` (1)

### `copyLayoutRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `freshLayoutArrays` (1)

### `taskOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:144` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `provenanceNotice` (1)

### `promptRecorded`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/handedBack.ts:30` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `unsentTaken` (1)

### `codexRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4973` | Self: 0.0% (1.0ms) | Total: 0.1% (32.0ms) | Samples: 1

**Called by:**
- `shapeAs` (28)

**Calls:**
- `shape` (26)
- `shape` (1)

### `drawn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:167` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `some` (1)

### `shape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4951` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `codexRuns` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10275` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `min`
`[native code]` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `withTail` (1)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:432` | Self: 0.0% (1.0ms) | Total: 0.0% (3.4ms) | Samples: 1

**Called by:**
- `runIn` (3)

**Calls:**
- `end` (1)
- `end` (1)

### `spanTimes`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:83` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `wallSpan` (1)

### `sameShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `sameShape` (1)

### `lineCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4679` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `deferLateSteers`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `isFailed`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:222` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `settleNextSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1146` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:175` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `memberKind`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:101` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `memberOf` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1416` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `some` (1)

### `isPlumbingCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/hiddenTools.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `forEach`
`[native code]` | Self: 0.0% (1.0ms) | Total: 0.0% (14.2ms) | Samples: 1

**Called by:**
- `say` (7)
- `think` (5)
- `visit` (1)

**Calls:**
- `(anonymous)` (4)
- `(anonymous)` (3)
- `(anonymous)` (3)
- `record` (1)
- `(anonymous)` (1)

### `memberOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `foldBackgroundRuns` (1)

### `isEdit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `filter` (1)

### `lateSteersLast`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1835` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `landSteer`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2704` | Self: 0.0% (1.0ms) | Total: 0.1% (21.7ms) | Samples: 1

**Called by:**
- `shapedTurn` (16)
- `notedLiveShape` (4)

**Calls:**
- `workKey` (12)
- `workKey` (1)
- `workKey` (1)
- `workKey` (1)
- `workKey` (1)
- `workKey` (1)
- `workKey` (1)
- `workKey` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10479` | Self: 0.0% (1.0ms) | Total: 0.0% (3.2ms) | Samples: 1

**Called by:**
- `reduce` (3)

**Calls:**
- `promptAuthor` (2)

### `followWindow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/i18n.ts:69` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `currentLanguage` (1)

### `compactionRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `settleCompactions` (1)

### `rowFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:424` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `pullRequestRowKey` (1)

### `openFolds`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1305` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `id`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:618` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `promptOf` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2963` | Self: 0.0% (1.0ms) | Total: 0.0% (2.0ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)
- `notedLiveShape` (1)

**Calls:**
- `copyDataProperties` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10947` | Self: 0.0% (1.0ms) | Total: 0.1% (34.4ms) | Samples: 1

**Called by:**
- `reduce` (27)

**Calls:**
- `set` (9)
- `set` (4)
- `set` (3)
- `set` (3)
- `set` (2)
- `set` (2)
- `set` (1)
- `set` (1)
- `set` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2571` | Self: 0.0% (1.0ms) | Total: 0.1% (19.9ms) | Samples: 1

**Called by:**
- `shapedTurn` (11)
- `notedLiveShape` (7)

**Calls:**
- `filter` (17)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2667` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `steeredLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:839` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `(module)` (1)

### `member`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:65` | Self: 0.0% (1.0ms) | Total: 0.1% (18.1ms) | Samples: 1

**Called by:**
- `joins` (16)

**Calls:**
- `get` (11)
- `get` (4)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4873` | Self: 0.0% (1.0ms) | Total: 0.0% (8.3ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (7)

**Calls:**
- `some` (6)

### `/\s+/`
`[native code]` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `isPullRequestCommand` (1)

### `renderRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3359` | Self: 0.0% (1.0ms) | Total: 0.0% (16.0ms) | Samples: 1

**Called by:**
- `(anonymous)` (15)

**Calls:**
- `flatMap` (14)

### `isWorkedLine`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2014` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `rowGridMark` (1)

### `/(?<!\S)(?:--body(?:-file)?\|--title\|-b\|-t)(?:=\|\s+)((?:\\[\s\S]\|"(?:[^"\\]\|\\.)*"\|'[^']*'\|[^\s\\;&\|()"'])+)/g`
`[native code]` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `callText` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1554` | Self: 0.0% (1.0ms) | Total: 0.0% (17.9ms) | Samples: 1

**Called by:**
- `turnViewFrom` (16)

**Calls:**
- `cutLongRuns` (10)
- `cutLongRuns` (2)
- `afterSends` (2)
- `afterSends` (1)

### `prefixFlatMap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `read` (1)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4864` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `answeredInChat`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:335` | Self: 0.0% (1.0ms) | Total: 0.1% (29.4ms) | Samples: 1

**Called by:**
- `reduceEvent` (11)
- `reduceEvent` (7)
- `endAssistantSegment` (3)
- `reduceEvent` (3)
- `reduceEvent` (2)
- `reduceEvent` (1)

**Calls:**
- `note` (26)

### `turnArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1378` | Self: 0.0% (1.0ms) | Total: 0.0% (3.0ms) | Samples: 1

**Called by:**
- `turnViewFrom` (3)

**Calls:**
- `experimentArm` (2)

### `isPullRequestCommand`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:165` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `callText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:132` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `pullRequestSourceCommand` (1)

### `reduceRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:454` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9938` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `readMcpCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:66` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `mcpCall` (1)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:324` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11952` | Self: 0.0% (1.0ms) | Total: 0.2% (42.3ms) | Samples: 1

**Called by:**
- `emit` (37)

**Calls:**
- `publishedSummary` (7)
- `publishedSummary` (7)
- `publishedSummary` (4)
- `publishedSummary` (3)
- `publishedSummary` (3)
- `publishedSummary` (2)
- `publishedSummary` (2)
- `publishedSummary` (2)
- `publishedSummary` (1)
- `publishedSummary` (1)
- `publishedSummary` (1)
- `publishedSummary` (1)
- `publishedSummary` (1)
- `publishedSummary` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1977` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `map` (1)

### `reduceLiveState`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `livesUnderHeader`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4148` | Self: 0.0% (1.0ms) | Total: 0.0% (3.5ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (3)

**Calls:**
- `some` (2)

### `stuckAttention`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/loopEpisode.ts:35` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `publishedSummary` (1)

### `liveCompaction`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4417` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10565` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `endedTail`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3206` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4866` | Self: 0.0% (1.0ms) | Total: 0.1% (22.3ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (20)

**Calls:**
- `keepsRow` (16)
- `some` (3)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4552` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (1)

### `promptRecorded`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/handedBack.ts:27` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `unsentTaken` (1)

### `namedIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:873` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10953` | Self: 0.0% (1.0ms) | Total: 0.1% (27.2ms) | Samples: 1

**Called by:**
- `reduce` (24)

**Calls:**
- `appendThought` (14)
- `appendThought` (8)
- `appendThought` (1)

### `list`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shellCommands` (1)

### `compound`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:106` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `list` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:154` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4433` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `advance` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10889` | Self: 0.0% (1.0ms) | Total: 0.0% (3.6ms) | Samples: 1

**Called by:**
- `reduce` (3)

**Calls:**
- `copyDataProperties` (2)

### `suggestionFenced`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `stoppingOpens`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `isVisiblyEmptyText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:8` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `isVisiblyEmptyMessage` (1)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:170` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `keptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:100` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2720` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `notedLiveShape` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11937` | Self: 0.0% (1.0ms) | Total: 0.1% (19.5ms) | Samples: 1

**Called by:**
- `emit` (17)

**Calls:**
- `publishedSubagentViews` (14)
- `publishedSubagentViews` (1)
- `publishedSubagentViews` (1)

### `subsessionCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/subsessionCalls.ts:71` | Self: 0.0% (1.0ms) | Total: 0.2% (49.8ms) | Samples: 1

**Called by:**
- `startOf` (45)

**Calls:**
- `mcpCall` (33)
- `mcpCall` (10)
- `mcpCall` (1)

### `isMuseTodoCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/hiddenTools.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:917` | Self: 0.0% (1.0ms) | Total: 0.2% (37.0ms) | Samples: 1

**Called by:**
- `emitNow` (33)

**Calls:**
- `markOneRowChange` (17)
- `markOneRowChange` (7)
- `markOneRowChange` (4)
- `markOneRowChange` (3)
- `markOneRowChange` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11892` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `emit` (1)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:400` | Self: 0.0% (1.0ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `runIn` (2)

**Calls:**
- `has` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1406` | Self: 0.0% (1.0ms) | Total: 0.0% (6.7ms) | Samples: 1

**Called by:**
- `filter` (6)

**Calls:**
- `hiddenInBackground` (5)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2961` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `think`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4564` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `liveClock` (1)

### `liveCompaction`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (1)

### `turnChangedFiles`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:372` | Self: 0.0% (1.0ms) | Total: 0.0% (3.4ms) | Samples: 1

**Called by:**
- `shapeTurn` (2)

**Calls:**
- `isEditTool` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:970` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `advance` (1)

### `turnTotals`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11279` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `markBackgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11153` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10719` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:323` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10066` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `advance` (1)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:275` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `isThought`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/thoughts.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `turnChangedFiles`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:397` | Self: 0.0% (1.0ms) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `shapeTurn` (2)

**Calls:**
- `performIteration` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10508` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1973` | Self: 0.0% (1.0ms) | Total: 0.0% (4.7ms) | Samples: 1

**Called by:**
- `map` (4)

**Calls:**
- `copyDataProperties` (3)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2699` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:342` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `set` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10671` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11918` | Self: 0.0% (1.0ms) | Total: 0.0% (2.0ms) | Samples: 1

**Called by:**
- `emit` (2)

**Calls:**
- `noteReplace` (1)

### `lastWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:153` | Self: 0.0% (1.0ms) | Total: 0.0% (1.9ms) | Samples: 1

**Called by:**
- `shapeTurn` (2)

**Calls:**
- `execWrapUp` (1)

### `isPullRequestCommand`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:146` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `withSubagentLines`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/runningTray.ts:448` | Self: 0.0% (1.0ms) | Total: 0.8% (156.5ms) | Samples: 1

**Called by:**
- `advance` (139)

**Calls:**
- `read` (40)
- `read` (34)
- `read` (24)
- `read` (13)
- `read` (11)
- `read` (8)
- `read` (4)
- `read` (2)
- `read` (1)
- `read` (1)

### `hasTimestamp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/timestamps.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `turnClock` (1)

### `activityFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:405` | Self: 0.0% (1.0ms) | Total: 1.1% (213.4ms) | Samples: 1

**Called by:**
- `rowFindings` (193)

**Calls:**
- `cachedToolFindings` (183)
- `cachedToolFindings` (4)
- `cachedToolFindings` (4)
- `cachedToolFindings` (1)

### `isOwnTurnLine`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1947` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `headsIncomingTurn` (1)

### `startsWith`
`[native code]` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `find` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2472` | Self: 0.0% (1.0ms) | Total: 0.0% (6.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (6)

**Calls:**
- `lastWalkthrough` (3)
- `lastWalkthrough` (2)

### `wallSpan`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:165` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `turnClock` (1)

### `changedFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `keepOrdered` (1)

### `answeringPerson`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1349` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10477` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `inputIsFresh`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/tokenSplit.ts:55` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `resultTokenSplit` (1)

### `anonymous`
`[native code]` | Self: 0.0% (1.0ms) | Total: 0.1% (30.3ms) | Samples: 1

**Called by:**
- `require` (3)

**Calls:**
- `(anonymous)` (1)
- `(anonymous)` (1)

### `isFailed`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `statusEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2808` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `rowEdge` (1)

### `isTurnPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:883` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `createSimulation` (1)

### `splitsFold`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1904` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `startsFold` (1)

### `trim`
`[native code]` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `sendingTo` (1)

### `liveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3604` | Self: 0.0% (1.0ms) | Total: 4.1% (754.4ms) | Samples: 1

**Called by:**
- `notedLiveShape` (671)
- `(anonymous)` (1)

**Calls:**
- `shapeLiveTurn` (604)
- `shapeLiveTurn` (45)
- `shapeLiveTurn` (12)
- `shapeLiveTurn` (4)
- `shapeLiveTurn` (3)
- `shapeLiveTurn` (3)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:153` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `transcriptGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2397` | Self: 0.0% (999us) | Total: 0.0% (999us) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11747` | Self: 0.0% (998us) | Total: 0.0% (998us) | Samples: 1

**Called by:**
- `emitNow` (1)

### `receivedAgentMessages`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2218` | Self: 0.0% (998us) | Total: 0.0% (998us) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11901` | Self: 0.0% (997us) | Total: 0.0% (997us) | Samples: 1

**Called by:**
- `emit` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4208` | Self: 0.0% (997us) | Total: 0.0% (997us) | Samples: 1

**Called by:**
- `advance` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:641` | Self: 0.0% (995us) | Total: 0.0% (995us) | Samples: 1

**Called by:**
- `advance` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11983` | Self: 0.0% (995us) | Total: 0.0% (995us) | Samples: 1

**Called by:**
- `emit` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2479` | Self: 0.0% (993us) | Total: 0.0% (993us) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `transcriptGapScale`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/chatDisplay.ts:909` | Self: 0.0% (992us) | Total: 0.0% (992us) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:767` | Self: 0.0% (992us) | Total: 0.0% (992us) | Samples: 1

**Called by:**
- `advance` (1)

### `topsIncomingTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1910` | Self: 0.0% (992us) | Total: 0.0% (992us) | Samples: 1

**Called by:**
- `gridMark` (1)

### `turnWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:138` | Self: 0.0% (992us) | Total: 0.0% (992us) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `autoResumeAttempt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/autoResumeStatus.ts:8` | Self: 0.0% (990us) | Total: 0.0% (990us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `answeringPerson`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1356` | Self: 0.0% (990us) | Total: 0.0% (990us) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `(anonymous)`
`/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/cjs/react.development.js:609` | Self: 0.0% (989us) | Total: 0.0% (989us) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `withSubagentLines`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/runningTray.ts:449` | Self: 0.0% (989us) | Total: 0.0% (989us) | Samples: 1

**Called by:**
- `advance` (1)

### `isContinuationFooter`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2939` | Self: 0.0% (989us) | Total: 0.0% (989us) | Samples: 1

**Called by:**
- `footerEdge` (1)

### `isVisiblyEmptyMessage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:36` | Self: 0.0% (988us) | Total: 0.0% (988us) | Samples: 1

**Called by:**
- `withoutDrafts` (1)

### `footerWorkingGapLook`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:308` | Self: 0.0% (988us) | Total: 0.0% (988us) | Samples: 1

**Called by:**
- `transcriptGap` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2461` | Self: 0.0% (987us) | Total: 0.0% (987us) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `foregroundAgents`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4605` | Self: 0.0% (986us) | Total: 0.0% (986us) | Samples: 1

**Called by:**
- `codexLiveTurn` (1)

### `isVisiblyEmptyMessage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:61` | Self: 0.0% (986us) | Total: 0.3% (70.9ms) | Samples: 1

**Called by:**
- `retainVisibleReplies` (15)
- `answeringPerson` (7)
- `continuationStart` (6)
- `retainVisibleReplies` (6)
- `shapedTurn` (6)
- `(anonymous)` (6)
- `repliesInFold` (5)
- `shapedTurn` (4)
- `ownSteerIn` (2)
- `withoutDrafts` (2)
- `shapeLiveRows` (2)
- `(anonymous)` (1)
- `(anonymous)` (1)

**Calls:**
- `isBareAgentText` (47)
- `isVisiblyEmptyText` (13)
- `isVisiblyEmptyText` (1)
- `isVisiblyEmptyText` (1)

### `shellCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:138` | Self: 0.0% (986us) | Total: 0.3% (66.2ms) | Samples: 1

**Called by:**
- `pullRequestSourceCommand` (60)

**Calls:**
- `list` (51)
- `list` (3)
- `list` (2)
- `list` (2)
- `list` (1)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:345` | Self: 0.0% (985us) | Total: 0.0% (985us) | Samples: 1

**Called by:**
- `(module)` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:833` | Self: 0.0% (984us) | Total: 0.0% (984us) | Samples: 1

**Called by:**
- `advance` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11921` | Self: 0.0% (984us) | Total: 0.0% (15.7ms) | Samples: 1

**Called by:**
- `emit` (15)

**Calls:**
- `takeChangedProgress` (8)
- `takeChangedProgress` (6)

### `join`
`[native code]` | Self: 0.0% (984us) | Total: 0.0% (984us) | Samples: 1

**Called by:**
- `compound` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2290` | Self: 0.0% (983us) | Total: 0.0% (983us) | Samples: 1

**Called by:**
- `findIndex` (1)

### `usageStatsOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/usageStats.ts:57` | Self: 0.0% (983us) | Total: 0.0% (983us) | Samples: 1

**Called by:**
- `sameUsageStats` (1)

### `rowFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:423` | Self: 0.0% (983us) | Total: 1.3% (237.8ms) | Samples: 1

**Called by:**
- `pullRequestRowKey` (216)

**Calls:**
- `activityFindings` (193)
- `activityFindings` (13)
- `activityFindings` (8)
- `activityFindings` (1)

### `isStepRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (983us) | Total: 0.0% (983us) | Samples: 1

**Called by:**
- `isLiveStep` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (982us) | Total: 0.0% (982us) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `tool`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:489` | Self: 0.0% (982us) | Total: 0.0% (982us) | Samples: 1

**Called by:**
- `background` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3009` | Self: 0.0% (981us) | Total: 0.0% (981us) | Samples: 1

**Called by:**
- `notedLiveShape` (1)

### `member`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:66` | Self: 0.0% (981us) | Total: 0.1% (25.1ms) | Samples: 1

**Called by:**
- `joins` (23)

**Calls:**
- `set` (18)
- `readMember` (2)
- `readMember` (2)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` | Self: 0.0% (981us) | Total: 0.0% (981us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2934` | Self: 0.0% (980us) | Total: 0.0% (980us) | Samples: 1

**Called by:**
- `notedLiveShape` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10343` | Self: 0.0% (978us) | Total: 0.0% (978us) | Samples: 1

**Called by:**
- `reduce` (1)

### `isTakeaway`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4998` | Self: 0.0% (976us) | Total: 0.2% (51.3ms) | Samples: 1

**Called by:**
- `answerAt` (31)
- `repliesIn` (15)

**Calls:**
- `isWorkNarration` (20)
- `isWorkNarration` (8)
- `isWorkNarration` (6)
- `isWorkNarration` (6)
- `isWorkNarration` (4)
- `every` (1)

### `tailGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:393` | Self: 0.0% (976us) | Total: 0.0% (976us) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` | Self: 0.0% (975us) | Total: 0.0% (975us) | Samples: 1

**Called by:**
- `cachedToolFindings` (1)

### `compactionOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:32` | Self: 0.0% (975us) | Total: 0.0% (975us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11037` | Self: 0.0% (975us) | Total: 0.0% (975us) | Samples: 1

**Called by:**
- `reduce` (1)

### `noteKeptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:41` | Self: 0.0% (975us) | Total: 0.0% (975us) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `sentByChief`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (975us) | Total: 0.0% (975us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `citeBackground`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9480` | Self: 0.0% (973us) | Total: 0.0% (973us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `steadyRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1600` | Self: 0.0% (972us) | Total: 0.0% (972us) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:187` | Self: 0.0% (971us) | Total: 0.1% (23.6ms) | Samples: 1

**Called by:**
- `reduceEvent` (21)

**Calls:**
- `stringify` (20)

### `isBeforeFooter`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (970us) | Total: 0.0% (970us) | Samples: 1

**Called by:**
- `footerEdge` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9577` | Self: 0.0% (970us) | Total: 0.0% (970us) | Samples: 1

**Called by:**
- `find` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:864` | Self: 0.0% (969us) | Total: 0.0% (969us) | Samples: 1

**Called by:**
- `advance` (1)

### `transcriptGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:320` | Self: 0.0% (967us) | Total: 0.0% (967us) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:352` | Self: 0.0% (967us) | Total: 0.0% (4.5ms) | Samples: 1

**Called by:**
- `set` (4)

**Calls:**
- `ownsSlot` (3)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2717` | Self: 0.0% (967us) | Total: 0.0% (2.0ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)
- `notedLiveShape` (1)

**Calls:**
- `copyDataProperties` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9962` | Self: 0.0% (966us) | Total: 0.0% (14.9ms) | Samples: 1

**Called by:**
- `reduce` (13)

**Calls:**
- `chatThread` (7)
- `chatThread` (5)

### `startsSession`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` | Self: 0.0% (965us) | Total: 0.0% (965us) | Samples: 1

**Called by:**
- `reduce` (1)

### `sendingTo`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4703` | Self: 0.0% (965us) | Total: 0.0% (1.9ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (2)

**Calls:**
- `trim` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2988` | Self: 0.0% (965us) | Total: 0.0% (965us) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `record`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/composerStatusModel.ts:162` | Self: 0.0% (964us) | Total: 0.0% (964us) | Samples: 1

**Called by:**
- `readComposerStatus` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10876` | Self: 0.0% (963us) | Total: 0.0% (1.9ms) | Samples: 1

**Called by:**
- `reduce` (2)

**Calls:**
- `set` (1)

### `promptRoot`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:18140` | Self: 0.0% (963us) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)
- `reduceEvent` (1)

**Calls:**
- `/~resume-\d+$/` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10909` | Self: 0.0% (961us) | Total: 0.4% (73.4ms) | Samples: 1

**Called by:**
- `reduce` (68)

**Calls:**
- `delete` (29)
- `delete` (21)
- `delete` (9)
- `delete` (3)
- `delete` (2)
- `delete` (2)
- `delete` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:841` | Self: 0.0% (960us) | Total: 0.0% (2.9ms) | Samples: 1

**Called by:**
- `advance` (3)

**Calls:**
- `foldedWithoutWork` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5014` | Self: 0.0% (960us) | Total: 0.0% (960us) | Samples: 1

**Called by:**
- `every` (1)

### `turnFoldStyle`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:69` | Self: 0.0% (956us) | Total: 0.4% (89.2ms) | Samples: 1

**Called by:**
- `turnArms` (35)
- `shapeTurn` (27)
- `steeredLiveTurn` (16)
- `shapeTurn` (4)

**Calls:**
- `agentKey` (80)
- `agentKey` (1)

### `replySegment`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/records.ts` | Self: 0.0% (955us) | Total: 0.0% (955us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `shownNoticeBody`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:74` | Self: 0.0% (955us) | Total: 0.0% (955us) | Samples: 1

**Called by:**
- `promptOf` (1)

### `foldsAsWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2168` | Self: 0.0% (955us) | Total: 0.0% (955us) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `pullRequestRowKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:453` | Self: 0.0% (954us) | Total: 0.0% (954us) | Samples: 1

**Called by:**
- `set` (1)

### `workKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3351` | Self: 0.0% (954us) | Total: 0.0% (954us) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `prompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:135` | Self: 0.0% (952us) | Total: 0.0% (952us) | Samples: 1

**Called by:**
- `longRun` (1)

### `noticeBody`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:217` | Self: 0.0% (950us) | Total: 0.0% (1.9ms) | Samples: 1

**Called by:**
- `provenanceNotice` (2)

**Calls:**
- `split` (1)

### `reduceLiveState`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9073` | Self: 0.0% (950us) | Total: 0.0% (950us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11986` | Self: 0.0% (948us) | Total: 0.0% (4.3ms) | Samples: 1

**Called by:**
- `emit` (4)

**Calls:**
- `copyDataProperties` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10712` | Self: 0.0% (948us) | Total: 0.0% (948us) | Samples: 1

**Called by:**
- `reduce` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9925` | Self: 0.0% (948us) | Total: 0.0% (2.9ms) | Samples: 1

**Called by:**
- `reduce` (3)

**Calls:**
- `some` (2)

### `visit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts` | Self: 0.0% (948us) | Total: 0.0% (948us) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `turnCopyParts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:25` | Self: 0.0% (945us) | Total: 0.0% (945us) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4868` | Self: 0.0% (943us) | Total: 0.0% (16.4ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (16)

**Calls:**
- `earlierRun` (6)
- `earlierRun` (5)
- `earlierRun` (2)
- `earlierRun` (1)
- `some` (1)

### `callText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:133` | Self: 0.0% (943us) | Total: 0.0% (4.3ms) | Samples: 1

**Called by:**
- `pullRequestSourceCommand` (4)

**Calls:**
- `/(^\|[ \t;&\|])#.*$/gm` (3)

### `cliHost`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` | Self: 0.0% (942us) | Total: 0.0% (942us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10480` | Self: 0.0% (941us) | Total: 0.0% (4.9ms) | Samples: 1

**Called by:**
- `reduce` (5)

**Calls:**
- `cliHost` (3)
- `cliHost` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2402` | Self: 0.0% (940us) | Total: 0.1% (29.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (17)
- `notedLiveShape` (9)

**Calls:**
- `filter` (18)
- `withoutWrapUp` (7)

### `list`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:18` | Self: 0.0% (939us) | Total: 0.0% (3.2ms) | Samples: 1

**Called by:**
- `shellCommands` (3)

**Calls:**
- `includes` (2)

### `liveWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3849` | Self: 0.0% (937us) | Total: 0.0% (937us) | Samples: 1

**Called by:**
- `shapeLiveTurn` (1)

### `execWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts` | Self: 0.0% (935us) | Total: 0.0% (935us) | Samples: 1

**Called by:**
- `lastWrapUp` (1)

### `commandsFromUpdate`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/slashCommands.ts` | Self: 0.0% (934us) | Total: 0.0% (934us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `liveModes`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/permissionModes.ts` | Self: 0.0% (933us) | Total: 0.0% (933us) | Samples: 1

**Called by:**
- `publishedSummary` (1)

### `line`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:154` | Self: 0.0% (932us) | Total: 0.0% (932us) | Samples: 1

**Called by:**
- `provenanceNotice` (1)

### `endedBackgroundTurns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3260` | Self: 0.0% (931us) | Total: 0.0% (931us) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `footerEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (929us) | Total: 0.0% (929us) | Samples: 1

**Called by:**
- `rowEdge` (1)

### `reduceLiveState`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9114` | Self: 0.0% (928us) | Total: 0.0% (928us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10450` | Self: 0.0% (928us) | Total: 0.0% (928us) | Samples: 1

**Called by:**
- `reduce` (1)

### `startedTasks`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/taskLines.ts:20` | Self: 0.0% (927us) | Total: 0.0% (927us) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `replace`
`[native code]` | Self: 0.0% (926us) | Total: 0.0% (926us) | Samples: 1

**Called by:**
- `replace` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10061` | Self: 0.0% (925us) | Total: 0.0% (4.3ms) | Samples: 1

**Called by:**
- `reduce` (4)

**Calls:**
- `stopRunning` (3)

### `settleNextSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1114` | Self: 0.0% (925us) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `turnViewFrom` (2)

**Calls:**
- `Map` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10813` | Self: 0.0% (924us) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `reduce` (2)

**Calls:**
- `closeBatch` (1)

### `earlierRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4831` | Self: 0.0% (924us) | Total: 0.0% (5.9ms) | Samples: 1

**Called by:**
- `liveFoldHidesWork` (6)

**Calls:**
- `withoutDrafts` (2)
- `flatIntoArrayWithCallback` (2)
- `flatMap` (1)

### `pauseAssistantSegment`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11580` | Self: 0.0% (924us) | Total: 0.0% (15.8ms) | Samples: 1

**Called by:**
- `reduceEvent` (14)

**Calls:**
- `endAssistantSegment` (11)
- `endAssistantSegment` (2)

### `lineCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4694` | Self: 0.0% (924us) | Total: 0.0% (4.3ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (4)

**Calls:**
- `runningCall` (2)
- `runningCall` (1)

### `foldedRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:171` | Self: 0.0% (924us) | Total: 0.0% (924us) | Samples: 1

**Called by:**
- `foldMessageRuns` (1)

### `runningCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4655` | Self: 0.0% (924us) | Total: 0.0% (924us) | Samples: 1

**Called by:**
- `lineCall` (1)

### `tool`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:494` | Self: 0.0% (924us) | Total: 0.0% (10.5ms) | Samples: 1

**Called by:**
- `longRun` (10)

**Calls:**
- `toolEnd` (5)
- `toolEnd` (2)
- `toolEnd` (1)
- `record` (1)

### `backgroundTask`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:96` | Self: 0.0% (923us) | Total: 0.0% (923us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12019` | Self: 0.0% (921us) | Total: 0.0% (3.0ms) | Samples: 1

**Called by:**
- `emit` (3)

**Calls:**
- `copyDataProperties` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2362` | Self: 0.0% (920us) | Total: 0.0% (7.6ms) | Samples: 1

**Called by:**
- `shapedTurn` (7)

**Calls:**
- `drawnTurn` (6)

### `harnessWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:67` | Self: 0.0% (920us) | Total: 0.0% (920us) | Samples: 1

**Called by:**
- `foldBackgroundRuns` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12045` | Self: 0.0% (918us) | Total: 0.0% (918us) | Samples: 1

**Called by:**
- `emit` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10679` | Self: 0.0% (918us) | Total: 0.0% (918us) | Samples: 1

**Called by:**
- `reduce` (1)

### `isStopped`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (918us) | Total: 0.0% (918us) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `ownSteerIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (917us) | Total: 0.0% (917us) | Samples: 1

**Called by:**
- `steeredLiveTurn` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts` | Self: 0.0% (916us) | Total: 0.0% (916us) | Samples: 1

**Called by:**
- `find` (1)

### `showsTimestamp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/timestamps.ts` | Self: 0.0% (915us) | Total: 0.0% (915us) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `backgroundTask`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts` | Self: 0.0% (912us) | Total: 0.0% (912us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:938` | Self: 0.0% (910us) | Total: 0.0% (11.1ms) | Samples: 1

**Called by:**
- `advance` (10)

**Calls:**
- `findIndex` (9)

### `hidesContinuedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (910us) | Total: 0.0% (910us) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4351` | Self: 0.0% (905us) | Total: 0.0% (905us) | Samples: 1

**Called by:**
- `advance` (1)

### `toolWalkthrough`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/walkthroughModel.ts:141` | Self: 0.0% (904us) | Total: 0.0% (904us) | Samples: 1

**Called by:**
- `lastWalkthrough` (1)

### `mcpCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:56` | Self: 0.0% (904us) | Total: 0.0% (904us) | Samples: 1

**Called by:**
- `subsessionCall` (1)

### `list`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:20` | Self: 0.0% (902us) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `shellCommands` (2)

**Calls:**
- `includes` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10677` | Self: 0.0% (900us) | Total: 0.0% (16.7ms) | Samples: 1

**Called by:**
- `reduce` (15)

**Calls:**
- `pauseAssistantSegment` (14)

### `citeBackground`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9472` | Self: 0.0% (900us) | Total: 0.0% (900us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `bgDoneNotice`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/bgDoneNotice.ts` | Self: 0.0% (899us) | Total: 0.0% (899us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3369` | Self: 0.0% (897us) | Total: 0.0% (897us) | Samples: 1

**Called by:**
- `flatIntoArrayWithCallback` (1)

### `footerEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2958` | Self: 0.0% (897us) | Total: 0.0% (897us) | Samples: 1

**Called by:**
- `rowEdge` (1)

### `/\.{3,}\|\u2026/g`
`[native code]` | Self: 0.0% (896us) | Total: 0.0% (896us) | Samples: 1

**Called by:**
- `isWorkNarration` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10880` | Self: 0.0% (895us) | Total: 0.0% (895us) | Samples: 1

**Called by:**
- `reduce` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2927` | Self: 0.0% (881us) | Total: 0.0% (881us) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `markBackgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11172` | Self: 0.0% (0us) | Total: 0.0% (7.0ms) | Samples: 0

**Called by:**
- `reduceEvent` (6)

**Calls:**
- `set` (6)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11771` | Self: 0.0% (0us) | Total: 0.0% (1.9ms) | Samples: 0

**Called by:**
- `emitNow` (2)

**Calls:**
- `stuckAttention` (1)
- `copyDataProperties` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11071` | Self: 0.0% (0us) | Total: 0.0% (975us) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `compactionOf` (1)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:929` | Self: 0.0% (0us) | Total: 0.0% (7.1ms) | Samples: 0

**Called by:**
- `emitNow` (7)

**Calls:**
- `markPullRequestActivityVersion` (7)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11894` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `emit` (1)

**Calls:**
- `observeWorking` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10601` | Self: 0.0% (0us) | Total: 0.0% (981us) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `delete` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1504` | Self: 0.0% (0us) | Total: 0.2% (40.0ms) | Samples: 0

**Called by:**
- `turnViewFrom` (36)

**Calls:**
- `foldBackgroundRuns` (20)
- `foldBackgroundRuns` (7)
- `foldBackgroundRuns` (4)
- `foldBackgroundRuns` (3)
- `foldBackgroundRuns` (2)

### `endedBackgroundTurns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3261` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `endsDrawingRows` (1)

### `toolDiffs`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:32` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `mergeToolItem` (1)

**Calls:**
- `map` (1)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11774` | Self: 0.0% (0us) | Total: 0.0% (933us) | Samples: 0

**Called by:**
- `emitNow` (1)

**Calls:**
- `liveModes` (1)

### `answerAt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1807` | Self: 0.0% (0us) | Total: 0.2% (47.3ms) | Samples: 0

**Called by:**
- `foldSegments` (41)

**Calls:**
- `isTakeaway` (31)
- `isTakeaway` (6)
- `isTakeaway` (2)
- `isTakeaway` (2)

### `namedFirst`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:911` | Self: 0.0% (0us) | Total: 0.0% (2.3ms) | Samples: 0

**Called by:**
- `agentSigned` (2)

**Calls:**
- `exec` (2)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:928` | Self: 0.0% (0us) | Total: 0.0% (7.6ms) | Samples: 0

**Called by:**
- `emitNow` (7)

**Calls:**
- `publish` (7)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9961` | Self: 0.0% (0us) | Total: 0.0% (3.0ms) | Samples: 0

**Called by:**
- `reduce` (3)

**Calls:**
- `turnStopCause` (3)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:914` | Self: 0.0% (0us) | Total: 1.7% (308.4ms) | Samples: 0

**Called by:**
- `emitNow` (273)

**Calls:**
- `nextSeq` (192)
- `nextSeq` (80)
- `nextSeq` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10529` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `stoppingOpens` (1)

### `laneNotice`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/laneReport.ts:318` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `noticeOf` (1)

**Calls:**
- `test` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12001` | Self: 0.0% (0us) | Total: 0.0% (3.4ms) | Samples: 0

**Called by:**
- `emit` (3)

**Calls:**
- `copyDataProperties` (3)

### `turnArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1379` | Self: 0.0% (0us) | Total: 0.0% (3.6ms) | Samples: 0

**Called by:**
- `turnViewFrom` (3)

**Calls:**
- `experimentArm` (2)
- `experimentArm` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9959` | Self: 0.0% (0us) | Total: 0.0% (7.3ms) | Samples: 0

**Called by:**
- `reduce` (6)

**Calls:**
- `citeBackground` (2)
- `citeBackground` (1)
- `citeBackground` (1)
- `citeBackground` (1)
- `citeBackground` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2933` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `notedLiveShape` (1)

**Calls:**
- `copyDataProperties` (1)

### `memberOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:171` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `foldBackgroundRuns` (1)

**Calls:**
- `memberKind` (1)

### `tool`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:483` | Self: 0.0% (0us) | Total: 0.0% (969us) | Samples: 0

**Called by:**
- `longRun` (1)

**Calls:**
- `copyDataProperties` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:647` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `advance` (1)

**Calls:**
- `firstDateUnchanged` (1)

### `bound require`
`[native code]` | Self: 0.0% (0us) | Total: 0.1% (30.3ms) | Samples: 0

**Called by:**
- `(anonymous)` (2)
- `(anonymous)` (1)

**Calls:**
- `require` (3)

### `isWorkNarration`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5009` | Self: 0.0% (0us) | Total: 0.0% (4.8ms) | Samples: 0

**Called by:**
- `isTakeaway` (4)

**Calls:**
- `filter` (4)

### `incomingPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:364` | Self: 0.0% (0us) | Total: 0.0% (2.5ms) | Samples: 0

**Called by:**
- `reduceEvent` (2)

**Calls:**
- `withoutRelayLabelOfMessage` (2)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4406` | Self: 0.0% (0us) | Total: 0.1% (19.6ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (18)

**Calls:**
- `liveWait` (9)
- `liveWait` (4)
- `liveWait` (2)
- `liveWait` (2)
- `liveWait` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1458` | Self: 0.0% (0us) | Total: 0.0% (7.1ms) | Samples: 0

**Called by:**
- `turnViewFrom` (6)

**Calls:**
- `filter` (6)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1534` | Self: 0.0% (0us) | Total: 0.1% (21.5ms) | Samples: 0

**Called by:**
- `turnViewFrom` (19)

**Calls:**
- `findIndex` (13)
- `isAgentPrompt` (6)

### `toolEnd`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:503` | Self: 0.0% (0us) | Total: 0.0% (5.2ms) | Samples: 0

**Called by:**
- `tool` (5)

**Calls:**
- `update` (5)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3362` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `flatIntoArrayWithCallback` (2)

**Calls:**
- `renderCall` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10600` | Self: 0.0% (0us) | Total: 0.6% (121.3ms) | Samples: 0

**Called by:**
- `reduce` (109)

**Calls:**
- `set` (50)
- `set` (22)
- `set` (11)
- `set` (10)
- `set` (6)
- `set` (5)
- `set` (3)
- `set` (1)
- `set` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12018` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `emit` (2)

**Calls:**
- `copyDataProperties` (2)

### `unwrap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:156` | Self: 0.0% (0us) | Total: 0.0% (4.5ms) | Samples: 0

**Called by:**
- `runIn` (4)

**Calls:**
- `base` (4)

### `notedLiveShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3675` | Self: 0.0% (0us) | Total: 0.9% (175.0ms) | Samples: 0

**Called by:**
- `shapedTurn` (156)

**Calls:**
- `(anonymous)` (156)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10678` | Self: 0.0% (0us) | Total: 0.1% (29.0ms) | Samples: 0

**Called by:**
- `reduce` (26)

**Calls:**
- `delete` (26)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10283` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `isCacheCompaction` (1)

### `cachedToolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:358` | Self: 0.0% (0us) | Total: 1.1% (202.1ms) | Samples: 0

**Called by:**
- `activityFindings` (183)

**Calls:**
- `toolFindings` (111)
- `toolFindings` (36)
- `toolFindings` (9)
- `toolFindings` (8)
- `toolFindings` (6)
- `toolFindings` (4)
- `toolFindings` (4)
- `toolFindings` (4)
- `toolFindings` (1)

### `steeredLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4059` | Self: 0.0% (0us) | Total: 0.0% (4.5ms) | Samples: 0

**Called by:**
- `shapeTurn` (4)

**Calls:**
- `umbrellaSteers` (4)

### `cutLongRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/runParts.ts:32` | Self: 0.0% (0us) | Total: 0.0% (16.9ms) | Samples: 0

**Called by:**
- `shapedTurn` (10)
- `(anonymous)` (5)

**Calls:**
- `runParts` (15)

### `createSimulation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:242` | Self: 0.0% (0us) | Total: 0.0% (6.9ms) | Samples: 0

**Called by:**
- `(module)` (6)

**Calls:**
- `replay` (3)
- `replay` (2)
- `replay` (1)

### `say`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:321` | Self: 0.0% (0us) | Total: 0.0% (7.7ms) | Samples: 0

**Called by:**
- `longRun` (4)
- `longRun` (3)

**Calls:**
- `forEach` (7)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10737` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `copyDataProperties` (2)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11769` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `emitNow` (1)

**Calls:**
- `copyDataProperties` (1)

### `fromAgent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:328` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `incomingPrompt` (1)

**Calls:**
- `ownerRecord` (1)

### `tailGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:392` | Self: 0.0% (0us) | Total: 0.0% (12.4ms) | Samples: 0

**Called by:**
- `layoutConversation` (11)

**Calls:**
- `liveGapLook` (11)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10278` | Self: 0.0% (0us) | Total: 0.0% (899us) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `bgDoneNotice` (1)

### `turnClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4196` | Self: 0.0% (0us) | Total: 0.0% (4.4ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (2)
- `shapeTurn` (2)

**Calls:**
- `hasTimestamp` (2)
- `sentByPerson` (1)
- `hasTimestamp` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3014` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `notedLiveShape` (1)

**Calls:**
- `some` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1405` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `turnViewFrom` (1)

**Calls:**
- `openBackgroundRuns` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10577` | Self: 0.0% (0us) | Total: 0.0% (4.1ms) | Samples: 0

**Called by:**
- `reduce` (4)

**Calls:**
- `stopSeesTurnOpen` (2)
- `stopSeesTurnOpen` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11029` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `filter` (2)

**Calls:**
- `isCompletedPlumbingTool` (2)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4256` | Self: 0.0% (0us) | Total: 0.0% (3.1ms) | Samples: 0

**Called by:**
- `advance` (3)

**Calls:**
- `prevDrawnRow` (3)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:12029` | Self: 0.0% (0us) | Total: 0.0% (975us) | Samples: 0

**Called by:**
- `emit` (1)

**Calls:**
- `nativeBefore` (1)

### `list`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts:27` | Self: 0.0% (0us) | Total: 0.3% (56.1ms) | Samples: 0

**Called by:**
- `shellCommands` (51)

**Calls:**
- `compound` (12)
- `compound` (12)
- `compound` (9)
- `compound` (7)
- `compound` (6)
- `compound` (4)
- `compound` (1)

### `noteKeptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:39` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `sorted` (1)

**Calls:**
- `get` (1)

### `(module)`
`/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/marked/lib/marked.esm.js:14` | Self: 0.0% (0us) | Total: 0.0% (926us) | Samples: 0

**Calls:**
- `replace` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10354` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `offerResult` (1)

### `footerEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2956` | Self: 0.0% (0us) | Total: 0.0% (989us) | Samples: 0

**Called by:**
- `rowEdge` (1)

**Calls:**
- `isContinuationFooter` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2719` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)
- `notedLiveShape` (1)

**Calls:**
- `copyDataProperties` (2)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:355` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `set` (1)

**Calls:**
- `changedFrom` (1)

### `(module)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/transcriptDisclosureModel.ts:420` | Self: 0.0% (0us) | Total: 0.0% (1.9ms) | Samples: 0

**Calls:**
- `(anonymous)` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11940` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `emit` (2)

**Calls:**
- `sessionEntryList` (2)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:323` | Self: 0.0% (0us) | Total: 26.7% (4.82s) | Samples: 0

**Called by:**
- `(module)` (4321)

**Calls:**
- `seekReplay` (2791)
- `seekReplay` (1514)
- `seekReplay` (16)

### `bareWorked`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5303` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `turnViewFrom` (1)

**Calls:**
- `isEmptyFooter` (1)

### `latestRunSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4922` | Self: 0.0% (0us) | Total: 0.0% (14.2ms) | Samples: 0

**Called by:**
- `liveFoldHidesWork` (13)

**Calls:**
- `steps` (13)

### `gridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1900` | Self: 0.0% (0us) | Total: 0.1% (22.7ms) | Samples: 0

**Called by:**
- `layoutConversation` (20)

**Calls:**
- `noticeUnderFooter` (16)
- `wokenUnderFooter` (4)

### `resultTokenSplit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/tokenSplit.ts:80` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `inputIsFresh` (1)

### `carryOpenCalls`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9577` | Self: 0.0% (0us) | Total: 0.0% (1.9ms) | Samples: 0

**Called by:**
- `reduceEvent` (2)

**Calls:**
- `find` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10941` | Self: 0.0% (0us) | Total: 0.0% (3.3ms) | Samples: 0

**Called by:**
- `reduce` (3)

**Calls:**
- `landSteer` (2)
- `landSteer` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10966` | Self: 0.0% (0us) | Total: 0.0% (3.1ms) | Samples: 0

**Called by:**
- `reduce` (3)

**Calls:**
- `isTodoToolCall` (2)
- `isMuseTodoCall` (1)

### `tool`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:488` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `longRun` (1)

**Calls:**
- `copyDataProperties` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:788` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `advance` (1)

**Calls:**
- `isAnswer` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:3459` | Self: 0.0% (0us) | Total: 0.0% (9.6ms) | Samples: 0

**Called by:**
- `every` (9)

**Calls:**
- `isQuietThought` (8)
- `isThought` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1540` | Self: 0.0% (0us) | Total: 0.0% (9.0ms) | Samples: 0

**Called by:**
- `turnViewFrom` (8)

**Calls:**
- `isVisiblyEmptyMessage` (6)
- `isVisiblyEmptyMessage` (2)

### `say`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:320` | Self: 0.0% (0us) | Total: 0.0% (15.8ms) | Samples: 0

**Called by:**
- `longRun` (13)
- `longRun` (1)

**Calls:**
- `chunked` (8)
- `chunked` (6)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1443` | Self: 0.0% (0us) | Total: 0.0% (10.0ms) | Samples: 0

**Called by:**
- `turnViewFrom` (9)

**Calls:**
- `filter` (9)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10349` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `clear` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10647` | Self: 0.0% (0us) | Total: 0.1% (18.5ms) | Samples: 0

**Called by:**
- `reduce` (17)

**Calls:**
- `compactionRows` (11)
- `compactionRows` (6)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:630` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `incomingPrompt` (1)

**Calls:**
- `id` (1)

### `require`
`[native code]` | Self: 0.0% (0us) | Total: 0.1% (30.3ms) | Samples: 0

**Called by:**
- `bound require` (3)

**Calls:**
- `anonymous` (3)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3923` | Self: 0.0% (0us) | Total: 0.0% (16.0ms) | Samples: 0

**Called by:**
- `shapeLiveTurn` (15)

**Calls:**
- `experimentArm` (8)
- `experimentArm` (3)
- `experimentArm` (3)
- `experimentArm` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2468` | Self: 0.0% (0us) | Total: 0.0% (4.3ms) | Samples: 0

**Called by:**
- `shapedTurn` (4)

**Calls:**
- `steeredAsk` (3)
- `steeredAsk` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1488` | Self: 0.0% (0us) | Total: 0.0% (6.5ms) | Samples: 0

**Called by:**
- `turnViewFrom` (6)

**Calls:**
- `foldsInOrder` (6)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:550` | Self: 0.0% (0us) | Total: 0.0% (10.1ms) | Samples: 0

**Called by:**
- `reduceEvent` (9)

**Calls:**
- `Symbol` (9)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10430` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `some` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10371` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `isRetryContinuation` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3006` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)
- `notedLiveShape` (1)

**Calls:**
- `foldTailTurns` (2)

### `transcriptGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:348` | Self: 0.0% (0us) | Total: 0.0% (988us) | Samples: 0

**Called by:**
- `layoutConversation` (1)

**Calls:**
- `footerWorkingGapLook` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10288` | Self: 0.0% (0us) | Total: 0.0% (4.9ms) | Samples: 0

**Called by:**
- `reduce` (4)

**Calls:**
- `stopSeesTurnOpen` (4)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10721` | Self: 0.0% (0us) | Total: 0.0% (17.9ms) | Samples: 0

**Called by:**
- `reduce` (17)

**Calls:**
- `copyDataProperties` (10)
- `turnTotals` (5)
- `turnTotals` (1)
- `turnTotals` (1)

### `replay`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:2210` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `createSimulation` (2)

**Calls:**
- `AcpmuxDirectClient` (2)

### `toolDiffs`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:31` | Self: 0.0% (0us) | Total: 0.0% (9.1ms) | Samples: 0

**Called by:**
- `mergeToolItem` (8)

**Calls:**
- `filter` (8)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10648` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `some` (2)

### `backgroundEnds`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:537` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `longRun` (2)

**Calls:**
- `splice` (2)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:859` | Self: 0.0% (0us) | Total: 0.0% (5.7ms) | Samples: 0

**Called by:**
- `(module)` (4)

**Calls:**
- `backgroundEnds` (2)
- `backgroundEnds` (2)

### `turnArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1377` | Self: 0.0% (0us) | Total: 0.0% (3.2ms) | Samples: 0

**Called by:**
- `turnViewFrom` (3)

**Calls:**
- `experimentArm` (2)
- `experimentArm` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10586` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `carryPrompts` (2)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1402` | Self: 0.0% (0us) | Total: 0.0% (3.4ms) | Samples: 0

**Called by:**
- `turnViewFrom` (3)

**Calls:**
- `openFolds` (2)
- `openFolds` (1)

### `startsFold`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1914` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `foldSegments` (1)

**Calls:**
- `splitsFold` (1)

### `transcriptGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:345` | Self: 0.0% (0us) | Total: 0.0% (2.3ms) | Samples: 0

**Called by:**
- `layoutConversation` (2)

**Calls:**
- `workedHeadGap` (2)

### `showsTimestamp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/timestamps.ts:31` | Self: 0.0% (0us) | Total: 0.0% (4.4ms) | Samples: 0

**Called by:**
- `turnViewFrom` (4)

**Calls:**
- `hasTimestamp` (4)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:325` | Self: 0.0% (0us) | Total: 0.0% (3.1ms) | Samples: 0

**Called by:**
- `forEach` (3)

**Calls:**
- `record` (1)
- `record` (1)
- `record` (1)

### `(module)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/i18n.ts:57` | Self: 0.0% (0us) | Total: 0.2% (41.5ms) | Samples: 0

**Calls:**
- `resolveLanguage` (1)

### `turnEnd`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:622` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `longRun` (2)

**Calls:**
- `record` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2436` | Self: 0.0% (0us) | Total: 0.0% (3.0ms) | Samples: 0

**Called by:**
- `shapedTurn` (3)

**Calls:**
- `find` (3)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:557` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `reduceEvent` (2)

**Calls:**
- `dropOrdered` (2)

### `(module)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/permissions/cardHeight.ts:29` | Self: 0.0% (0us) | Total: 0.0% (1.9ms) | Samples: 0

**Calls:**
- `step` (1)

### `workedHeadGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:274` | Self: 0.0% (0us) | Total: 0.0% (3.1ms) | Samples: 0

**Called by:**
- `layoutConversation` (3)

**Calls:**
- `rowGapLook` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10752` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `deferLateSteers` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10282` | Self: 0.0% (0us) | Total: 0.0% (3.0ms) | Samples: 0

**Called by:**
- `reduce` (3)

**Calls:**
- `autoResumeAttempt` (2)
- `autoResumeAttempt` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4437` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `advance` (1)

**Calls:**
- `trimPreparedRows` (1)

### `think`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:283` | Self: 0.0% (0us) | Total: 0.0% (8.7ms) | Samples: 0

**Called by:**
- `longRun` (8)

**Calls:**
- `forEach` (5)
- `chunked` (2)
- `chunked` (1)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:856` | Self: 0.0% (0us) | Total: 0.0% (982us) | Samples: 0

**Called by:**
- `(module)` (1)

**Calls:**
- `background` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1998` | Self: 0.0% (0us) | Total: 0.0% (940us) | Samples: 0

**Called by:**
- `flatIntoArrayWithCallback` (1)

**Calls:**
- `isSubagentGroup` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2496` | Self: 0.0% (0us) | Total: 0.0% (5.8ms) | Samples: 0

**Called by:**
- `shapedTurn` (3)
- `notedLiveShape` (2)

**Calls:**
- `steerDialogueIn` (2)
- `steerDialogueIn` (2)
- `steerDialogueIn` (1)

### `workKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3347` | Self: 0.0% (0us) | Total: 0.0% (919us) | Samples: 0

**Called by:**
- `shapeTurn` (1)

**Calls:**
- `mix` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3963` | Self: 0.0% (0us) | Total: 0.0% (3.4ms) | Samples: 0

**Called by:**
- `shapeLiveTurn` (3)

**Calls:**
- `turnHeaderId` (3)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:287` | Self: 0.0% (0us) | Total: 0.0% (932us) | Samples: 0

**Called by:**
- `forEach` (1)

**Calls:**
- `update` (1)

### `supersededFooters`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3544` | Self: 0.0% (0us) | Total: 0.0% (4.5ms) | Samples: 0

**Called by:**
- `shapedTurn` (4)

**Calls:**
- `some` (4)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1787` | Self: 0.0% (0us) | Total: 0.0% (6.7ms) | Samples: 0

**Called by:**
- `some` (6)

**Calls:**
- `renderCall` (6)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:515` | Self: 0.0% (0us) | Total: 0.0% (15.9ms) | Samples: 0

**Called by:**
- `turnViewFrom` (14)

**Calls:**
- `add` (14)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:857` | Self: 0.0% (0us) | Total: 0.0% (5.8ms) | Samples: 0

**Called by:**
- `(module)` (5)

**Calls:**
- `say` (4)
- `say` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10714` | Self: 0.0% (0us) | Total: 0.0% (3.1ms) | Samples: 0

**Called by:**
- `reduce` (3)

**Calls:**
- `set` (2)
- `set` (1)

### `shapeLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3787` | Self: 0.0% (0us) | Total: 0.2% (50.9ms) | Samples: 0

**Called by:**
- `liveTurn` (45)

**Calls:**
- `filter` (45)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:270` | Self: 0.0% (0us) | Total: 0.2% (48.9ms) | Samples: 0

**Called by:**
- `(anonymous)` (37)
- `shapedTurn` (7)

**Calls:**
- `joins` (44)

### `background`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:521` | Self: 0.0% (0us) | Total: 0.0% (982us) | Samples: 0

**Called by:**
- `longRun` (1)

**Calls:**
- `tool` (1)

### `settleNextSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1113` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `turnViewFrom` (1)

**Calls:**
- `Map` (1)

### `currentLanguage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/i18n.ts:79` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `liveShellLabel` (1)

**Calls:**
- `followWindow` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4330` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (2)

**Calls:**
- `liveCompaction` (1)
- `liveCompaction` (1)

### `agentSigned`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:958` | Self: 0.0% (0us) | Total: 0.0% (2.3ms) | Samples: 0

**Called by:**
- `promptOf` (2)

**Calls:**
- `namedFirst` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2481` | Self: 0.0% (0us) | Total: 0.2% (39.9ms) | Samples: 0

**Called by:**
- `notedLiveShape` (19)
- `shapedTurn` (17)

**Calls:**
- `repliesIn` (23)
- `repliesIn` (10)
- `repliesIn` (3)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11765` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `emitNow` (1)

**Calls:**
- `copyDataProperties` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2891` | Self: 0.0% (0us) | Total: 0.0% (10.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (8)

**Calls:**
- `turnChangedFiles` (3)
- `turnChangedFiles` (2)
- `turnChangedFiles` (2)
- `some` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10976` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `get` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:260` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `prefixFlatMap` (2)

**Calls:**
- `(anonymous)` (2)

### `noticeOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:81` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `appendLaneNotice` (1)

**Calls:**
- `laneNotice` (1)

### `toolEnd`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:500` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `tool` (1)

**Calls:**
- `record` (1)

### `visit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:29` | Self: 0.0% (0us) | Total: 0.0% (13.3ms) | Samples: 0

**Called by:**
- `layoutConversation` (12)

**Calls:**
- `hasMessage` (12)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:719` | Self: 0.0% (0us) | Total: 0.0% (928us) | Samples: 0

**Called by:**
- `advance` (1)

**Calls:**
- `max` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1446` | Self: 0.0% (0us) | Total: 0.0% (910us) | Samples: 0

**Called by:**
- `filter` (1)

**Calls:**
- `hidesContinuedSummary` (1)

### `rowGridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2020` | Self: 0.0% (0us) | Total: 0.0% (955us) | Samples: 0

**Called by:**
- `gridMark` (1)

**Calls:**
- `isIncomingRunLine` (1)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:858` | Self: 0.0% (0us) | Total: 0.0% (2.9ms) | Samples: 0

**Called by:**
- `(module)` (3)

**Calls:**
- `turnEnd` (2)
- `turnEnd` (1)

### `think`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4562` | Self: 0.0% (0us) | Total: 0.0% (15.3ms) | Samples: 0

**Called by:**
- `liveClock` (12)
- `liveClock` (2)

**Calls:**
- `dated` (14)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1411` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `turnViewFrom` (1)

**Calls:**
- `get` (1)

### `openBefore`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/backgroundSpans.ts:73` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `openBackgroundsBefore` (1)

**Calls:**
- `filter` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:194` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `reduceEvent` (2)

**Calls:**
- `callDescription` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2930` | Self: 0.0% (0us) | Total: 0.0% (3.0ms) | Samples: 0

**Called by:**
- `notedLiveShape` (2)
- `shapedTurn` (1)

**Calls:**
- `copyDataProperties` (3)

### `gridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1905` | Self: 0.0% (0us) | Total: 0.0% (992us) | Samples: 0

**Called by:**
- `layoutConversation` (1)

**Calls:**
- `topsIncomingTurn` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10531` | Self: 0.0% (0us) | Total: 0.0% (963us) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `promptRoot` (1)

### `settleCompactions`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11454` | Self: 0.0% (0us) | Total: 0.5% (91.0ms) | Samples: 0

**Called by:**
- `reduceEvent` (57)
- `reduceEvent` (25)

**Calls:**
- `compactionRows` (46)
- `compactionRows` (33)
- `compactionRows` (2)
- `compactionRows` (1)

### `turnEnd`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:623` | Self: 0.0% (0us) | Total: 0.0% (908us) | Samples: 0

**Called by:**
- `longRun` (1)

**Calls:**
- `record` (1)

### `rowGridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2023` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `gridMark` (1)

**Calls:**
- `isLiveThought` (1)

### `noteChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:467` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `set` (1)

**Calls:**
- `push` (1)

### `publishedSubagentViews`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:15989` | Self: 0.0% (0us) | Total: 0.0% (15.9ms) | Samples: 0

**Called by:**
- `emitNow` (14)

**Calls:**
- `views` (5)
- `views` (5)
- `views` (4)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:163` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `keys` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4312` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (1)

**Calls:**
- `compactPrompt` (1)

### `steeredLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4060` | Self: 0.0% (0us) | Total: 0.0% (917us) | Samples: 0

**Called by:**
- `shapeTurn` (1)

**Calls:**
- `ownSteerIn` (1)

### `AcpmuxDirectClient`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:2064` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `replay` (2)

**Calls:**
- `(anonymous)` (1)
- `(anonymous)` (1)

### `rowGridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2022` | Self: 0.0% (0us) | Total: 0.0% (7.2ms) | Samples: 0

**Called by:**
- `gridMark` (7)

**Calls:**
- `isLiveStep` (6)
- `isLiveStep` (1)

### `started`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:127` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `longRun` (1)

**Calls:**
- `record` (1)

### `(anonymous)`
`/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/jsx-runtime.js:6` | Self: 0.0% (0us) | Total: 0.1% (28.3ms) | Samples: 0

**Calls:**
- `bound require` (1)

### `reduceRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:432` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `isTerminal` (1)

### `liveWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3848` | Self: 0.0% (0us) | Total: 0.0% (3.7ms) | Samples: 0

**Called by:**
- `shapeLiveTurn` (1)

**Calls:**
- `isWrapUp` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2488` | Self: 0.0% (0us) | Total: 0.0% (7.3ms) | Samples: 0

**Called by:**
- `notedLiveShape` (6)
- `shapedTurn` (1)

**Calls:**
- `experimentArm` (6)
- `experimentArm` (1)

### `(anonymous)`
`/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/cjs/react.development.js:1283` | Self: 0.0% (0us) | Total: 0.0% (989us) | Samples: 0

**Called by:**
- `anonymous` (1)

**Calls:**
- `(anonymous)` (1)

### `isVisiblyEmptyMessage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:47` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `isBareAgentText` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:4193` | Self: 0.0% (0us) | Total: 0.0% (13.1ms) | Samples: 0

**Called by:**
- `advance` (12)

**Calls:**
- `transcriptLineRow` (12)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2414` | Self: 0.0% (0us) | Total: 0.0% (11.0ms) | Samples: 0

**Called by:**
- `notedLiveShape` (6)
- `shapedTurn` (4)

**Calls:**
- `turnFoldStyle` (6)
- `turnFoldStyle` (4)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10996` | Self: 0.0% (0us) | Total: 0.6% (118.3ms) | Samples: 0

**Called by:**
- `reduce` (104)

**Calls:**
- `mergeToolItem` (21)
- `mergeToolItem` (19)
- `mergeToolItem` (10)
- `mergeToolItem` (10)
- `mergeToolItem` (9)
- `mergeToolItem` (8)
- `mergeToolItem` (6)
- `mergeToolItem` (5)
- `mergeToolItem` (3)
- `mergeToolItem` (2)
- `mergeToolItem` (2)
- `mergeToolItem` (2)
- `mergeToolItem` (2)
- `mergeToolItem` (1)
- `mergeToolItem` (1)
- `mergeToolItem` (1)
- `mergeToolItem` (1)
- `mergeToolItem` (1)

### `provenanceNotice`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:182` | Self: 0.0% (0us) | Total: 0.0% (932us) | Samples: 0

**Called by:**
- `promptOf` (1)

**Calls:**
- `line` (1)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:558` | Self: 0.0% (0us) | Total: 0.0% (5.0ms) | Samples: 0

**Called by:**
- `incomingPrompt` (5)

**Calls:**
- `provenanceNotice` (3)
- `provenanceNotice` (1)
- `provenanceNotice` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11021` | Self: 0.0% (0us) | Total: 0.1% (25.5ms) | Samples: 0

**Called by:**
- `reduce` (23)

**Calls:**
- `some` (23)

### `answeringPerson`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1357` | Self: 0.0% (0us) | Total: 0.0% (9.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (8)

**Calls:**
- `isVisiblyEmptyMessage` (7)
- `isVisiblyEmptyMessage` (1)

### `(module)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/scripts/measure/chat-sim-step-cost.ts:12` | Self: 0.0% (0us) | Total: 0.1% (23.8ms) | Samples: 0

**Calls:**
- `createSimulation` (7)
- `createSimulation` (6)
- `createSimulation` (2)
- `createSimulation` (1)
- `createSimulation` (1)
- `createSimulation` (1)
- `createSimulation` (1)

### `afterHead`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/relayEnvelope.ts:69` | Self: 0.0% (0us) | Total: 0.0% (2.5ms) | Samples: 0

**Called by:**
- `withoutRelayLabelOfMessage` (2)

**Calls:**
- `exec` (2)

### `citeBackground`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9475` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `reduceEvent` (2)

**Calls:**
- `keys` (2)

### `note`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4555` | Self: 0.0% (0us) | Total: 0.1% (35.0ms) | Samples: 0

**Called by:**
- `liveClock` (12)
- `liveClock` (10)
- `liveClock` (9)

**Calls:**
- `dated` (31)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:284` | Self: 0.0% (0us) | Total: 0.0% (3.2ms) | Samples: 0

**Called by:**
- `forEach` (3)

**Calls:**
- `record` (2)
- `record` (1)

### `liveShellLabel`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4726` | Self: 0.0% (0us) | Total: 0.0% (6.2ms) | Samples: 0

**Called by:**
- `codexLiveTurn` (3)
- `liveWait` (3)

**Calls:**
- `translatorFor` (3)
- `translatorFor` (2)
- `currentLanguage` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10750` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `copyDataProperties` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10348` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `clear` (1)

### `outside`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2766` | Self: 0.0% (0us) | Total: 0.1% (23.5ms) | Samples: 0

**Called by:**
- `shapeTurn` (22)

**Calls:**
- `flatMap` (22)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:166` | Self: 0.0% (0us) | Total: 0.0% (4.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (3)
- `(anonymous)` (1)

**Calls:**
- `withoutHatEnds` (4)

### `latestRunSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4916` | Self: 0.0% (0us) | Total: 0.0% (9.6ms) | Samples: 0

**Called by:**
- `liveFoldHidesWork` (9)

**Calls:**
- `isQuietThought` (9)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10894` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `copyDataProperties` (2)

### `takeChangedProgress`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:90` | Self: 0.0% (0us) | Total: 0.0% (6.6ms) | Samples: 0

**Called by:**
- `emitNow` (6)

**Calls:**
- `fromEntries` (6)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10597` | Self: 0.0% (0us) | Total: 0.1% (27.5ms) | Samples: 0

**Called by:**
- `reduce` (25)

**Calls:**
- `settleCompactions` (25)

### `firstDateUnchanged`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:597` | Self: 0.0% (0us) | Total: 0.1% (24.7ms) | Samples: 0

**Called by:**
- `turnViewFrom` (21)
- `turnViewFrom` (1)

**Calls:**
- `showsTimestamp` (22)

### `startOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/taskLines.ts:33` | Self: 0.0% (0us) | Total: 0.2% (51.0ms) | Samples: 0

**Called by:**
- `startedTasks` (46)

**Calls:**
- `subsessionCall` (45)
- `subsessionCall` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2897` | Self: 0.0% (0us) | Total: 0.1% (19.1ms) | Samples: 0

**Called by:**
- `shapedTurn` (13)
- `notedLiveShape` (4)

**Calls:**
- `turnCopyParts` (6)
- `turnCopyParts` (5)
- `turnCopyParts` (4)
- `turnCopyParts` (1)
- `turnCopyParts` (1)

### `keepsRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4885` | Self: 0.0% (0us) | Total: 0.2% (44.0ms) | Samples: 0

**Called by:**
- `shape` (23)
- `liveFoldHidesWork` (16)

**Calls:**
- `some` (39)

### `showsTimestamp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/timestamps.ts:33` | Self: 0.0% (0us) | Total: 0.1% (31.4ms) | Samples: 0

**Called by:**
- `firstDateUnchanged` (22)
- `turnViewFrom` (6)

**Calls:**
- `hasTimestamp` (28)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2439` | Self: 0.0% (0us) | Total: 0.1% (18.5ms) | Samples: 0

**Called by:**
- `shapedTurn` (12)
- `notedLiveShape` (5)

**Calls:**
- `turnWork` (8)
- `turnWork` (4)
- `turnWork` (3)
- `turnWork` (1)
- `turnWork` (1)

### `with`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts:58` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `nextSeq` (2)

**Calls:**
- `RowSeq` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10476` | Self: 0.0% (0us) | Total: 0.0% (3.5ms) | Samples: 0

**Called by:**
- `reduce` (3)

**Calls:**
- `copyDataProperties` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10665` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `landSteer` (2)

### `createSimulation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:243` | Self: 0.0% (0us) | Total: 0.0% (8.8ms) | Samples: 0

**Called by:**
- `(module)` (7)

**Calls:**
- `Map` (4)
- `map` (3)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11767` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `emitNow` (1)

**Calls:**
- `copyDataProperties` (1)

### `foldSegments`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1946` | Self: 0.0% (0us) | Total: 0.0% (4.2ms) | Samples: 0

**Called by:**
- `shapeTurn` (4)

**Calls:**
- `filter` (4)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2928` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `notedLiveShape` (1)

**Calls:**
- `copyDataProperties` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:727` | Self: 0.0% (0us) | Total: 0.0% (5.6ms) | Samples: 0

**Called by:**
- `advance` (5)

**Calls:**
- `filter` (4)
- `slice` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11088` | Self: 0.0% (0us) | Total: 0.0% (933us) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `compactionRows` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10355` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `offersShown` (1)

### `footerEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2954` | Self: 0.0% (0us) | Total: 0.0% (3.4ms) | Samples: 0

**Called by:**
- `rowEdge` (3)

**Calls:**
- `isBeforeFooter` (1)
- `isBeforeFooter` (1)
- `isBeforeFooter` (1)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:930` | Self: 0.0% (0us) | Total: 0.0% (7.0ms) | Samples: 0

**Called by:**
- `emitNow` (6)

**Calls:**
- `markPullRequestCommandVersion` (6)

### `isAgentPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2154` | Self: 0.0% (0us) | Total: 0.0% (7.7ms) | Samples: 0

**Called by:**
- `shapedTurn` (6)
- `shapedTurn` (1)

**Calls:**
- `isReceivedLine` (7)

### `emit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11622` | Self: 0.0% (0us) | Total: 0.1% (36.0ms) | Samples: 0

**Called by:**
- `seekReplay` (34)

**Calls:**
- `pageShown` (34)

### `nextSeq`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:942` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `sorted` (1)

**Calls:**
- `withTail` (1)

### `supersededFooters`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3527` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `sentSteer` (1)

### `livesUnderHeader`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4147` | Self: 0.0% (0us) | Total: 0.0% (14.7ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (14)

**Calls:**
- `experimentArm` (13)
- `experimentArm` (1)

### `isLiveStep`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1888` | Self: 0.0% (0us) | Total: 0.0% (9.3ms) | Samples: 0

**Called by:**
- `rowGridMark` (6)
- `rowEdge` (3)

**Calls:**
- `isLiveLine` (8)
- `isStepRow` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1566` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `turnViewFrom` (1)

**Calls:**
- `set` (1)

### `repliesIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2070` | Self: 0.0% (0us) | Total: 0.0% (11.0ms) | Samples: 0

**Called by:**
- `shapeTurn` (10)

**Calls:**
- `some` (10)

### `replay`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:2215` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `createSimulation` (1)

**Calls:**
- `sort` (1)

### `replay`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:2214` | Self: 0.0% (0us) | Total: 0.0% (3.5ms) | Samples: 0

**Called by:**
- `createSimulation` (3)

**Calls:**
- `filter` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:800` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `advance` (1)

**Calls:**
- `some` (1)

### `replace`
`/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/marked/lib/marked.esm.js:13` | Self: 0.0% (0us) | Total: 0.0% (926us) | Samples: 0

**Called by:**
- `(module)` (1)

**Calls:**
- `replace` (1)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:563` | Self: 0.0% (0us) | Total: 0.0% (955us) | Samples: 0

**Called by:**
- `incomingPrompt` (1)

**Calls:**
- `shownNoticeBody` (1)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:199` | Self: 0.0% (0us) | Total: 0.6% (121.8ms) | Samples: 0

**Called by:**
- `cachedToolFindings` (111)

**Calls:**
- `pullRequestSourceCommand` (111)

### `headsIncomingTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:1942` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `gridMark` (1)

**Calls:**
- `isOwnTurnLine` (1)

### `umbrellaSteers`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5202` | Self: 0.0% (0us) | Total: 0.0% (4.5ms) | Samples: 0

**Called by:**
- `steeredLiveTurn` (4)

**Calls:**
- `experimentArm` (3)
- `experimentArm` (1)

### `harnessIntoStretches`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2196` | Self: 0.0% (0us) | Total: 0.0% (3.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (3)

**Calls:**
- `filter` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9909` | Self: 0.0% (0us) | Total: 0.0% (8.9ms) | Samples: 0

**Called by:**
- `reduce` (8)

**Calls:**
- `unsentTaken` (7)
- `unsentTaken` (1)

### `reduceRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:495` | Self: 0.0% (0us) | Total: 0.2% (46.4ms) | Samples: 0

**Called by:**
- `reduce` (42)

**Calls:**
- `noteNotRun` (30)
- `noteNotRun` (10)
- `noteNotRun` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:15142` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `AcpmuxDirectClient` (1)

**Calls:**
- `HoverPrefetch` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3948` | Self: 0.0% (0us) | Total: 0.1% (27.2ms) | Samples: 0

**Called by:**
- `shapeLiveTurn` (25)

**Calls:**
- `livesUnderHeader` (14)
- `livesUnderHeader` (8)
- `livesUnderHeader` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:795` | Self: 0.0% (0us) | Total: 0.0% (5.5ms) | Samples: 0

**Called by:**
- `advance` (5)

**Calls:**
- `retryTargetAt` (5)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1528` | Self: 0.0% (0us) | Total: 0.0% (2.5ms) | Samples: 0

**Called by:**
- `turnViewFrom` (2)

**Calls:**
- `findIndex` (1)
- `isAgentPrompt` (1)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:309` | Self: 0.0% (0us) | Total: 0.0% (15.3ms) | Samples: 0

**Called by:**
- `reduceEvent` (10)
- `reduceEvent` (4)

**Calls:**
- `putOrder` (14)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:178` | Self: 0.0% (0us) | Total: 0.0% (3.0ms) | Samples: 0

**Called by:**
- `shapedTurn` (2)
- `(anonymous)` (1)

**Calls:**
- `harnessWork` (1)
- `memberOf` (1)
- `memberOf` (1)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:513` | Self: 0.0% (0us) | Total: 0.1% (19.7ms) | Samples: 0

**Called by:**
- `turnViewFrom` (18)

**Calls:**
- `isVisiblyEmptyMessage` (15)
- `isVisiblyEmptyMessage` (3)

### `livesUnderHeader`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4165` | Self: 0.0% (0us) | Total: 0.0% (8.9ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (8)

**Calls:**
- `ownSteerIn` (5)
- `headsOwnTurn` (3)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:616` | Self: 0.0% (0us) | Total: 0.0% (2.3ms) | Samples: 0

**Called by:**
- `incomingPrompt` (2)

**Calls:**
- `agentSigned` (2)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4376` | Self: 0.0% (0us) | Total: 0.0% (986us) | Samples: 0

**Called by:**
- `shapeLiveRows` (1)

**Calls:**
- `foregroundAgents` (1)

### `workKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3345` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `shapeTurn` (1)

**Calls:**
- `mix` (1)

### `rowEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2949` | Self: 0.0% (0us) | Total: 0.0% (5.8ms) | Samples: 0

**Called by:**
- `layoutConversation` (4)
- `layoutConversation` (1)

**Calls:**
- `keepsReplyRoom` (4)
- `keepsReplyRoom` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4300` | Self: 0.0% (0us) | Total: 0.0% (5.4ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (5)

**Calls:**
- `liveLineFrame` (5)

### `withoutHatEnds`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:157` | Self: 0.0% (0us) | Total: 0.0% (4.2ms) | Samples: 0

**Called by:**
- `foldBackgroundRuns` (4)

**Calls:**
- `some` (4)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:581` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `incomingPrompt` (1)

**Calls:**
- `ownerRecord` (1)

### `(anonymous)`
`/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/index.js:6` | Self: 0.0% (0us) | Total: 0.0% (1.9ms) | Samples: 0

**Calls:**
- `bound require` (2)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts:853` | Self: 0.0% (0us) | Total: 0.0% (17.7ms) | Samples: 0

**Called by:**
- `(module)` (16)

**Calls:**
- `say` (13)
- `say` (3)

### `promptEndsBackground`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:1913` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `openBackgroundsBefore` (1)

### `answerAt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1799` | Self: 0.0% (0us) | Total: 0.0% (2.3ms) | Samples: 0

**Called by:**
- `foldSegments` (2)

**Calls:**
- `some` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2710` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `shapedTurn` (2)

**Calls:**
- `copyDataProperties` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2434` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)
- `notedLiveShape` (1)

**Calls:**
- `foldsInOrder` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10942` | Self: 0.0% (0us) | Total: 0.0% (12.2ms) | Samples: 0

**Called by:**
- `reduce` (11)

**Calls:**
- `endAssistantSegment` (10)
- `endAssistantSegment` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10286` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `suggestionFenced` (1)

### `prompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:136` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `longRun` (1)

**Calls:**
- `record` (1)

### `think`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4560` | Self: 0.0% (0us) | Total: 0.0% (8.1ms) | Samples: 0

**Called by:**
- `liveClock` (7)

**Calls:**
- `dated` (7)

### `sameUsageStats`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/usageStats.ts:86` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `publishedSummary` (2)

**Calls:**
- `usageStatsOf` (1)
- `usageStatsOf` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11046` | Self: 0.0% (0us) | Total: 0.1% (19.1ms) | Samples: 0

**Called by:**
- `reduce` (16)

**Calls:**
- `markBackgroundCall` (6)
- `markBackgroundCall` (4)
- `markBackgroundCall` (2)
- `markBackgroundCall` (2)
- `markBackgroundCall` (1)
- `markBackgroundCall` (1)

### `withSender`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:391` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `senderRecord` (1)

### `dated`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4553` | Self: 0.0% (0us) | Total: 0.3% (58.5ms) | Samples: 0

**Called by:**
- `note` (31)
- `think` (14)
- `think` (7)

**Calls:**
- `hasTimestamp` (52)

### `transcriptGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:380` | Self: 0.0% (0us) | Total: 0.0% (3.6ms) | Samples: 0

**Called by:**
- `layoutConversation` (3)

**Calls:**
- `liveStepGap` (3)

### `turnArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1376` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `turnViewFrom` (1)

**Calls:**
- `experimentArm` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1556` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `turnViewFrom` (2)

**Calls:**
- `some` (2)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1452` | Self: 0.0% (0us) | Total: 0.0% (5.4ms) | Samples: 0

**Called by:**
- `turnViewFrom` (5)

**Calls:**
- `foldBackgroundTurns` (5)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10729` | Self: 0.0% (0us) | Total: 0.0% (8.4ms) | Samples: 0

**Called by:**
- `reduce` (8)

**Calls:**
- `set` (2)
- `set` (2)
- `set` (2)
- `set` (1)
- `set` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10772` | Self: 0.0% (0us) | Total: 0.0% (7.1ms) | Samples: 0

**Called by:**
- `reduce` (7)

**Calls:**
- `reduceAgentPair` (2)
- `reduceLiveState` (2)
- `reduceLiveState` (1)
- `reduceLiveState` (1)
- `reduceLiveState` (1)

### `renderCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/renderCall.ts:45` | Self: 0.0% (0us) | Total: 0.0% (8.8ms) | Samples: 0

**Called by:**
- `(anonymous)` (6)
- `(anonymous)` (2)

**Calls:**
- `readCall` (8)

### `tool`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:478` | Self: 0.0% (0us) | Total: 0.0% (2.3ms) | Samples: 0

**Called by:**
- `longRun` (2)

**Calls:**
- `update` (2)

### `onlyQuietThoughts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:3459` | Self: 0.0% (0us) | Total: 0.0% (10.3ms) | Samples: 0

**Called by:**
- `drawsNoWork` (8)
- `(anonymous)` (1)

**Calls:**
- `every` (7)
- `mergeThoughts` (2)

### `supersededFooters`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3528` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `personCameIn` (1)

### `foldSegments`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1967` | Self: 0.0% (0us) | Total: 0.0% (4.9ms) | Samples: 0

**Called by:**
- `shapeTurn` (4)

**Calls:**
- `map` (4)

### `isFinalAnswer`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1871` | Self: 0.0% (0us) | Total: 0.0% (11.1ms) | Samples: 0

**Called by:**
- `(anonymous)` (9)
- `find` (1)

**Calls:**
- `isReply` (10)

### `(module)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/scripts/measure/chat-sim-step-cost.ts:11` | Self: 0.0% (0us) | Total: 0.4% (73.7ms) | Samples: 0

**Calls:**
- `longRun` (19)
- `longRun` (16)
- `longRun` (9)
- `longRun` (8)
- `longRun` (5)
- `longRun` (4)
- `longRun` (3)
- `longRun` (1)
- `longRun` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4839` | Self: 0.0% (0us) | Total: 0.0% (914us) | Samples: 0

**Called by:**
- `flatIntoArrayWithCallback` (1)

**Calls:**
- `cloneObject` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3361` | Self: 0.0% (0us) | Total: 0.0% (4.0ms) | Samples: 0

**Called by:**
- `flatIntoArrayWithCallback` (4)

**Calls:**
- `flatMap` (4)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2398` | Self: 0.0% (0us) | Total: 0.0% (11.5ms) | Samples: 0

**Called by:**
- `shapedTurn` (6)
- `notedLiveShape` (4)

**Calls:**
- `lastWrapUp` (6)
- `lastWrapUp` (2)
- `lastWrapUp` (1)
- `lastWrapUp` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:193` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `reduceEvent` (2)

**Calls:**
- `shellCommand` (2)

### `workedHeadGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:265` | Self: 0.0% (0us) | Total: 0.0% (2.3ms) | Samples: 0

**Called by:**
- `transcriptGap` (2)

**Calls:**
- `workedHeadGapLook` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10279` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `promptEndsBackground` (1)

### `createSimulation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:249` | Self: 0.0% (0us) | Total: 0.0% (3.4ms) | Samples: 0

**Called by:**
- `(module)` (2)

**Calls:**
- `sort` (2)

### `mcpCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:54` | Self: 0.0% (0us) | Total: 0.2% (36.2ms) | Samples: 0

**Called by:**
- `subsessionCall` (33)

**Calls:**
- `readMcpCall` (32)
- `readMcpCall` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/runningTray.ts:619` | Self: 0.0% (0us) | Total: 0.0% (7.7ms) | Samples: 0

**Called by:**
- `prefixFlatMap` (7)

**Calls:**
- `isSubagentGroup` (7)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10380` | Self: 0.0% (0us) | Total: 0.1% (30.3ms) | Samples: 0

**Called by:**
- `reduce` (27)

**Calls:**
- `incomingPrompt` (16)
- `incomingPrompt` (5)
- `incomingPrompt` (2)
- `incomingContext` (1)
- `withSender` (1)
- `incomingContext` (1)
- `withSender` (1)

### `provenanceNotice`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:201` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `promptOf` (1)

**Calls:**
- `slice` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4203` | Self: 0.0% (0us) | Total: 0.0% (9.8ms) | Samples: 0

**Called by:**
- `findIndex` (9)

**Calls:**
- `isFinalAnswer` (9)

### `liveStepGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts:91` | Self: 0.0% (0us) | Total: 0.0% (3.6ms) | Samples: 0

**Called by:**
- `transcriptGap` (3)

**Calls:**
- `gridLength` (3)

### `seekReplay`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:2251` | Self: 0.0% (0us) | Total: 17.2% (3.11s) | Samples: 0

**Called by:**
- `advance` (2791)

**Calls:**
- `emit` (2746)
- `emit` (34)
- `emit` (11)

### `steerDialogueIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5066` | Self: 0.0% (0us) | Total: 0.0% (2.3ms) | Samples: 0

**Called by:**
- `shapeTurn` (2)

**Calls:**
- `isReply` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2723` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `notedLiveShape` (1)

**Calls:**
- `copyDataProperties` (1)

### `nativeBefore`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:17307` | Self: 0.0% (0us) | Total: 0.0% (975us) | Samples: 0

**Called by:**
- `emitNow` (1)

**Calls:**
- `includes` (1)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:915` | Self: 0.0% (0us) | Total: 0.0% (11.3ms) | Samples: 0

**Called by:**
- `emitNow` (10)

**Calls:**
- `publishRowSeq` (10)

### `createSimulation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:250` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `(module)` (1)

**Calls:**
- `isTurnPrompt` (1)

### `isWorkNarration`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:5013` | Self: 0.0% (0us) | Total: 0.0% (9.3ms) | Samples: 0

**Called by:**
- `isTakeaway` (8)

**Calls:**
- `every` (8)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:285` | Self: 0.0% (0us) | Total: 0.0% (924us) | Samples: 0

**Called by:**
- `(anonymous)` (1)

**Calls:**
- `foldedRun` (1)

### `turnClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4194` | Self: 0.0% (0us) | Total: 0.0% (16.2ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (7)
- `shapeTurn` (7)

**Calls:**
- `continuationStart` (14)

### `resolveLanguage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/pages/shared/i18n.ts:18` | Self: 0.0% (0us) | Total: 0.2% (41.5ms) | Samples: 0

**Called by:**
- `(module)` (1)

**Calls:**
- `Set` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2693` | Self: 0.0% (0us) | Total: 0.0% (6.8ms) | Samples: 0

**Called by:**
- `shapedTurn` (5)
- `notedLiveShape` (1)

**Calls:**
- `flatIntoArrayWithCallback` (3)
- `flatMap` (3)

### `tool`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts:475` | Self: 0.0% (0us) | Total: 0.0% (1.9ms) | Samples: 0

**Called by:**
- `longRun` (2)

**Calls:**
- `record` (2)

### `(anonymous)`
`/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/cjs/react-jsx-runtime.development.js:350` | Self: 0.0% (0us) | Total: 0.1% (28.3ms) | Samples: 0

**Called by:**
- `anonymous` (1)

**Calls:**
- `(anonymous)` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2403` | Self: 0.0% (0us) | Total: 0.0% (17.1ms) | Samples: 0

**Called by:**
- `filter` (15)

**Calls:**
- `drawsNoWork` (9)
- `isVisiblyEmptyMessage` (2)
- `hidesEveryCall` (2)
- `onlyQuietThoughts` (1)
- `isVisiblyEmptyMessage` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2695` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `mixVersion` (1)

### `shape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4946` | Self: 0.0% (0us) | Total: 0.1% (29.8ms) | Samples: 0

**Called by:**
- `codexRuns` (26)

**Calls:**
- `keepsRow` (23)
- `some` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:9958` | Self: 0.0% (0us) | Total: 0.0% (5.4ms) | Samples: 0

**Called by:**
- `reduce` (5)

**Calls:**
- `backgroundTask` (2)
- `backgroundTask` (1)
- `backgroundTask` (1)
- `backgroundTask` (1)

### `readMcpCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:69` | Self: 0.0% (0us) | Total: 0.1% (35.1ms) | Samples: 0

**Called by:**
- `mcpCall` (32)

**Calls:**
- `parseJSON` (32)

### `visit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:300` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `imagesFromContent` (1)

**Calls:**
- `forEach` (1)

### `turnFoldStyle`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:70` | Self: 0.0% (0us) | Total: 0.0% (15.5ms) | Samples: 0

**Called by:**
- `shapeTurn` (6)
- `turnArms` (5)
- `shapeTurn` (3)

**Calls:**
- `claudeInPlace` (14)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4577` | Self: 0.0% (0us) | Total: 0.0% (10.0ms) | Samples: 0

**Called by:**
- `codexLiveTurn` (9)

**Calls:**
- `note` (9)

### `keepsReplyRoom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2735` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `rowEdge` (1)

**Calls:**
- `isBeforeFooter` (1)

### `isEdit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:359` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `filter` (2)

**Calls:**
- `some` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11034` | Self: 0.0% (0us) | Total: 1.4% (258.3ms) | Samples: 0

**Called by:**
- `reduce` (235)

**Calls:**
- `set` (212)
- `set` (11)
- `set` (7)
- `set` (4)
- `set` (1)

### `turnCopyParts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:39` | Self: 0.0% (0us) | Total: 0.0% (6.8ms) | Samples: 0

**Called by:**
- `shapeTurn` (6)

**Calls:**
- `filter` (6)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2901` | Self: 0.0% (0us) | Total: 0.0% (6.6ms) | Samples: 0

**Called by:**
- `shapedTurn` (6)

**Calls:**
- `githubConnectNeed` (3)
- `githubConnectNeed` (3)

### `isLineRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2866` | Self: 0.0% (0us) | Total: 0.0% (6.5ms) | Samples: 0

**Called by:**
- `isReceivedLine` (6)

**Calls:**
- `isIncomingRunLine` (6)

### `repliesInFold`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1919` | Self: 0.0% (0us) | Total: 0.0% (5.8ms) | Samples: 0

**Called by:**
- `some` (5)

**Calls:**
- `isVisiblyEmptyMessage` (5)

### `readComposerStatus`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/composerStatusModel.ts:203` | Self: 0.0% (0us) | Total: 0.0% (964us) | Samples: 0

**Called by:**
- `publishedSummary` (1)

**Calls:**
- `record` (1)

### `provenanceNotice`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:197` | Self: 0.0% (0us) | Total: 0.0% (3.0ms) | Samples: 0

**Called by:**
- `promptOf` (3)

**Calls:**
- `noticeBody` (2)
- `taskOf` (1)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:931` | Self: 0.0% (0us) | Total: 0.0% (4.6ms) | Samples: 0

**Called by:**
- `emitNow` (4)

**Calls:**
- `markTranscriptSummaryVersion` (4)

### `withoutDrafts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:3583` | Self: 0.0% (0us) | Total: 0.0% (4.3ms) | Samples: 0

**Called by:**
- `flatIntoArrayWithCallback` (4)

**Calls:**
- `filter` (4)

### `rowEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2948` | Self: 0.0% (0us) | Total: 0.0% (7.5ms) | Samples: 0

**Called by:**
- `layoutConversation` (6)
- `layoutConversation` (1)

**Calls:**
- `footerEdge` (3)
- `footerEdge` (1)
- `footerEdge` (1)
- `footerEdge` (1)
- `footerEdge` (1)

### `out`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:2570` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `(anonymous)` (2)

**Calls:**
- `some` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10993` | Self: 0.0% (0us) | Total: 0.0% (12.5ms) | Samples: 0

**Called by:**
- `reduce` (7)

**Calls:**
- `findIndex` (7)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10367` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `recordedPromptParts` (2)

### `callDescription`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts:218` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `mergeToolItem` (2)

**Calls:**
- `stringValue` (2)

### `foldSegments`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:1958` | Self: 0.0% (0us) | Total: 0.0% (6.8ms) | Samples: 0

**Called by:**
- `shapeTurn` (6)

**Calls:**
- `some` (5)
- `startsFold` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:11920` | Self: 0.0% (0us) | Total: 0.0% (12.1ms) | Samples: 0

**Called by:**
- `emit` (11)

**Calls:**
- `markAgentProgressSource` (10)
- `markAgentProgressSource` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:4325` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (1)

**Calls:**
- `liveWait` (1)

### `createSimulation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts:255` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `(module)` (1)

**Calls:**
- `endsTurn` (1)

### `openBackgroundsBefore`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:175` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `promptEndsBackground` (1)

**Calls:**
- `openBefore` (1)

### `reduceRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:471` | Self: 0.0% (0us) | Total: 0.7% (140.3ms) | Samples: 0

**Called by:**
- `reduce` (127)

**Calls:**
- `runIn` (76)
- `agentRun` (36)
- `runIn` (15)

### `agentRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:108` | Self: 0.0% (0us) | Total: 0.2% (39.2ms) | Samples: 0

**Called by:**
- `reduceRun` (36)

**Calls:**
- `runIn` (32)
- `runIn` (4)

### `claudeInPlace`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:67` | Self: 0.0% (0us) | Total: 0.0% (15.5ms) | Samples: 0

**Called by:**
- `turnFoldStyle` (14)

**Calls:**
- `experimentArm` (12)
- `experimentArm` (2)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts:556` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `noteChange` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:10664` | Self: 0.0% (0us) | Total: 0.3% (65.5ms) | Samples: 0

**Called by:**
- `reduce` (59)

**Calls:**
- `settleCompactions` (57)
- `settleCompactions` (2)

### `rowGridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2018` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `gridMark` (2)

**Calls:**
- `isEditCard` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts:359` | Self: 0.0% (0us) | Total: 0.0% (921us) | Samples: 0

**Called by:**
- `some` (1)

**Calls:**
- `isEditTool` (1)

### `withoutRelayLabelOfMessage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/relayEnvelope.ts:98` | Self: 0.0% (0us) | Total: 0.0% (2.5ms) | Samples: 0

**Called by:**
- `incomingPrompt` (2)

**Calls:**
- `afterHead` (2)

### `unsentTaken`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts:13270` | Self: 0.0% (0us) | Total: 0.0% (1.3ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `has` (1)

### `nextDrawnRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts:2874` | Self: 0.0% (0us) | Total: 0.0% (11.1ms) | Samples: 0

**Called by:**
- `layoutConversation` (8)
- `layoutConversation` (2)

**Calls:**
- `drawsNothing` (10)

## Files

| Self% | Self | File |
|------:|-----:|------|
| 34.4% | 6.20s | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 17.1% | 3.08s | `[native code]` |
| 14.6% | 2.63s | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/model.ts` |
| 13.2% | 2.38s | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 4.8% | 872.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct.ts` |
| 1.7% | 314.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowSeq.ts` |
| 1.7% | 306.7ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 1.2% | 224.0ms | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/index.js` |
| 0.7% | 136.6ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentRuns.ts` |
| 0.7% | 135.9ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.7% | 135.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.7% | 135.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/experiment.ts` |
| 0.7% | 133.6ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.7% | 128.3ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.6% | 117.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messageRuns.ts` |
| 0.6% | 110.4ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/summary/shellCommands.ts` |
| 0.6% | 108.4ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` |
| 0.4% | 87.8ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.4% | 72.3ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts` |
| 0.3% | 62.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/timestamps.ts` |
| 0.3% | 54.9ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/script.ts` |
| 0.2% | 39.6ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/shared/rowMemo.ts` |
| 0.2% | 36.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowUpdates.ts` |
| 0.2% | 36.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/rowChanges.ts` |
| 0.1% | 33.9ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/shared/agentKey.ts` |
| 0.1% | 28.3ms | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/cjs/react-jsx-runtime.development.js` |
| 0.1% | 27.4ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/thoughts.ts` |
| 0.1% | 26.9ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts` |
| 0.1% | 24.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/scripts/measure/chat-sim-step-cost.ts` |
| 0.1% | 23.8ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts` |
| 0.1% | 22.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts` |
| 0.1% | 22.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/experiments/hostSettings.ts` |
| 0.1% | 21.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.1% | 19.8ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` |
| 0.1% | 19.7ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/wrapUp.ts` |
| 0.1% | 19.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/runParts.ts` |
| 0.0% | 17.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts` |
| 0.0% | 11.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnCopy.ts` |
| 0.0% | 8.6ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/subagentRows.ts` |
| 0.0% | 8.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/sim/scenarios.ts` |
| 0.0% | 6.6ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/taskLines.ts` |
| 0.0% | 6.6ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/githubConnect.ts` |
| 0.0% | 6.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts` |
| 0.0% | 6.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts` |
| 0.0% | 6.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts` |
| 0.0% | 6.3ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/hiddenTools.ts` |
| 0.0% | 6.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/i18n.ts` |
| 0.0% | 6.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/runningTray.ts` |
| 0.0% | 5.3ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/renderCall.ts` |
| 0.0% | 5.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/walkthroughModel.ts` |
| 0.0% | 4.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/tokenSplit.ts` |
| 0.0% | 4.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts` |
| 0.0% | 4.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/handedBack.ts` |
| 0.0% | 3.9ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentNotice.ts` |
| 0.0% | 3.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/planScopeDriftStore.ts` |
| 0.0% | 3.3ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/commandActions.ts` |
| 0.0% | 3.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/autoResumeStatus.ts` |
| 0.0% | 2.9ms | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-fix-842b436ae9/real/webviews/node_modules/react/cjs/react.development.js` |
| 0.0% | 2.3ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/subsessionCalls.ts` |
| 0.0% | 2.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/inlinePrompt.ts` |
| 0.0% | 2.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/direct/records.ts` |
| 0.0% | 2.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/multiplayer/participants.ts` |
| 0.0% | 2.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/usageStats.ts` |
| 0.0% | 2.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/agentPairs.ts` |
| 0.0% | 1.9ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/permissions/cardHeight.ts` |
| 0.0% | 1.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/toolGroups.ts` |
| 0.0% | 1.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/subagents/retryState.ts` |
| 0.0% | 1.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/cacheCompaction.ts` |
| 0.0% | 1.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/hoverPrefetch.ts` |
| 0.0% | 1.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/offer/offersShown.ts` |
| 0.0% | 1.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/senderIdentity.ts` |
| 0.0% | 1.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/loopEpisode.ts` |
| 0.0% | 992us | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/chatDisplay.ts` |
| 0.0% | 964us | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/composerStatusModel.ts` |
| 0.0% | 934us | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/slashCommands.ts` |
| 0.0% | 933us | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/permissionModes.ts` |
| 0.0% | 899us | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim-fix/webviews/src/agent-session/acpmux/conversation/bgDoneNotice.ts` |
