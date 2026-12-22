#!/usr/bin/env python3
"""Where the iPhone Workspaces list spends the main thread (list-bench-ios.sh --sample): fold a macOS `sample` call
graph of the simulator app into buckets, twice:

- "work": per sample, the innermost frame that names a bucket (what the time was spent on: SwiftUI's graph, text
  measurement, the diffable apply, the store and inbox, Core Animation's commit...);
- "trigger": per sample, the outermost frame that names one (which step of the pipeline asked for it: the CA commit's
  layout pass, a cell's self-sizing, a store publication, the bench's own driving...).

Idle waits (mach_msg2_trap, kevent_id, ...) are not busy. Adapted from the Metal transcript lane's
metal_baseline_sample_summary.py (feat-cmux-next-metal-transcript-ios-baseline), with the list's own buckets.

    python3 -I list_bench_sample_summary.py SAMPLE.txt [OUT.json]
"""
import json
import re
import sys
from collections import Counter, defaultdict

# (bucket, keys): a frame names the first bucket one of whose keys it contains.
BUCKETS = [
    ("bench driver (not the app)", ["WorkspacesListBench", "OldWorkspacesBenchSurface", "ListBenchFrameStats"]),
    ("data: store / observation (AppStore, Observation)", ["AppStore.", "CmuxMobileModel.AppStore", "ObservationRegistrar",
                                                           "withObservationTracking", "_$observationRegistrar", "WorkspaceGroupFolds",
                                                           "WorkspacePayloadBox", "Workspace.==", "WorkspaceTab.==", "static Workspace.=="]),
    ("data: inbox / grouping / list model (WorkspaceInbox, WorkspacesListModel)",
     ["WorkspaceInbox", "WorkspaceListGrouping", "InboxMemo", "inboxMemo", "memoizedListModel", "WorkspacesListModel",
      "WorkspacesListPages", "WorkspacesListPlan", "ListApplyPlan", "WorkspacesList.listModel", "WorkspacesList.inbox",
      "WorkspaceRowModel", "WorkspacesListItem", "ListSectionIDs"]),
    ("diffable snapshot apply", ["NSDiffableDataSource", "UICollectionViewDiffableDataSource", "__UIDiffableDataSource",
                                 "_UIDiffableDataSource", "applyOrder", "applyLive", "applyInScreenSpace", "applyPending",
                                 "_UICollectionViewUpdate", "performBatchUpdates", "_endItemAnimations", "_updateWithItems",
                                 "reconfigureItems", "reconfigureShown"]),
    ("cell configure (dequeue, UIHostingConfiguration made)", ["WorkspacesListController.configure", "WorkspacesListController.fill",
                                                               "dequeueConfiguredReusableCell", "_createPreparedCellForItemAtIndexPath",
                                                               "cellForItemAtIndexPath", "UIHostingConfiguration.init",
                                                               "setContentConfiguration", "contentConfiguration", "_applyContentConfiguration",
                                                               "WorkspacesListCell"]),
    ("self-sizing (preferredLayoutAttributes, sizeThatFits)", ["preferredLayoutAttributesFitting", "systemLayoutSizeFitting",
                                                              "_preferredLayoutAttributesFittingAttributes", "sizeThatFits",
                                                              "WorkspacesHeightCache", "_selfSizing", "SelfSizing", "estimatedSize"]),
    ("text measurement / drawing (CoreText, TextKit)", ["CoreText", "TextKit", "NSLayoutManager", "NSTextLayout", "CTFramesetter",
                                                      "CTLine", "CTRun", "TLine", "TRun", "TFont", "UIFoundation", "NSStringDrawing",
                                                      "NSAttributedString", "boundingRect", "ResolvedStyledText", "StyledTextLayout",
                                                      "TextLayout", "OTL::", "u_strFromUTF8"]),
    ("SwiftUI graph / body / diffing (rows' UIHostingConfiguration)", ["SwiftUI", "AttributeGraph", "AG::", "_UIHostingView",
                                                                      "UIHostingContentView", "UIHosting", "WorkspaceListRow",
                                                                      "WorkspaceRow", "ViewGraph", "DisplayList"]),
    ("UIKit layout (collection layout, layoutSubviews)", ["layoutSubviews", "layoutIfNeeded", "_layoutSublayersOfLayer",
                                                         "UICollectionViewCompositionalLayout", "_UICollectionCompositionalLayout",
                                                         "NSCollectionLayout", "_UICollectionLayout", "UICollectionViewLayout",
                                                         "WorkspacesListLayout", "UICollectionView", "UIScrollView", "_UIView",
                                                         "NSISEngine", "updateConstraints", "UIView("]),
    ("Core Animation commit / render", ["CA::", "QuartzCore", "CoreAnimation", "CABackingStore", "CGContext", "CoreGraphics",
                                        "RenderBox", "drawRect", "CALayer", "CAMetal", "Metal"]),
    ("Swift runtime (retain/release, allocation, hashing)", ["swift_retain", "swift_release", "swift_allocObject", "swift_bridgeObject",
                                                              "objc_retain", "objc_release", "malloc", "free", "Hasher", "_swift_",
                                                              "swift_arrayInitWithCopy", "outlined copy", "outlined destroy",
                                                              "objc_msgSend"]),
]
DATA = {BUCKETS[1][0], BUCKETS[2][0]}
IDLE = ("mach_msg2_trap", "__psynch_cvwait", "__workq_kernreturn", "kevent_id", "__semwait_signal", "semaphore_wait_trap",
        "__ulock_wait", "__ulock_wait2", "kevent", "kevent64", "__select", "start_wqthread", "thread_start", "mach_msg_trap")


def bucket_of(name):
    for bucket, keys in BUCKETS:
        if any(k in name for k in keys):
            return bucket
    return None


line_re = re.compile(r"^([ +!:|]*)(\d+)\s+(.*?)\s+\(in ([^)]+)\)")
head_re = re.compile(r"^ {4}(\d+) (Thread_\d+.*)$")


def main():
    path, out = sys.argv[1], (sys.argv[2] if len(sys.argv) > 2 else None)
    threads, nodes, cur, in_graph = Counter(), [], None, False
    for raw in open(path, errors="replace"):
        line = raw.rstrip("\n")
        if line.startswith("Call graph:"):
            in_graph = True
            continue
        if not in_graph:
            continue
        if line.startswith(("Total number in stack", "Sort by top of stack", "Binary Images")):
            break
        h = head_re.match(line)
        if h:
            cur = h.group(2)
            threads[cur] += int(h.group(1))
            continue
        m = line_re.match(line)
        if m and cur:
            nodes.append((cur, len(m.group(1)), int(m.group(2)), m.group(3).strip(), m.group(4)))
    main_name = next((t for t in threads if "main-thread" in t), next(iter(threads), None))
    work, trigger, self_fn, incl_app = Counter(), Counter(), Counter(), Counter()
    work_fn = defaultdict(Counter)
    pair = Counter()
    idle = 0
    stack = []  # [depth, name, binary, count, childsum]

    def pop_to(depth):
        nonlocal idle
        while stack and stack[-1][0] >= depth:
            _, name, binary, count, child = stack.pop()
            s = count - child
            if s <= 0:
                continue
            if name in IDLE:
                idle += s
                continue
            chain = [name] + [x[1] for x in reversed(stack)]  # innermost first
            inner = next((b for b in map(bucket_of, chain) if b), "other (" + binary + ")")
            outer = next((b for b in map(bucket_of, reversed(chain)) if b), inner)
            work[inner] += s
            trigger[outer] += s
            pair[(outer, inner)] += s
            work_fn[inner][name[:110]] += s
            self_fn[name[:150]] += s

    for thread, depth, count, name, binary in nodes:
        if thread != main_name:
            continue
        pop_to(depth)
        if stack:
            stack[-1][4] += count
        if ("CmuxMobile" in binary or "CmuxMobile" in name) and all(x[1] != name for x in stack):
            incl_app[name[:150]] += count
        stack.append([depth, name, binary, count, 0])
    pop_to(-1)
    total = threads.get(main_name, 0)
    busy = total - idle
    data_ms = sum(v for k, v in work.items() if k in DATA)
    result = {
        "file": path,
        "mainThreadSamples": total,
        "mainBusySamples": busy,
        "dataFlowShareOfBusy": round(data_ms / busy, 3) if busy else 0,
        "benchShareOfBusy": round(work.get(BUCKETS[0][0], 0) / busy, 3) if busy else 0,
        "workMain": dict(work.most_common()),
        "triggerMain": dict(trigger.most_common()),
        "triggerToWorkTop": [[a, b, n] for (a, b), n in pair.most_common(25)],
        "workTopSelf": {b: work_fn[b].most_common(8) for b, _ in work.most_common(10)},
        "selfMainTop": self_fn.most_common(30),
        "inclusiveAppFunctionsMain": incl_app.most_common(40),
        "threads": dict(threads.most_common(8)),
    }
    text = json.dumps(result, indent=1)
    if out:
        open(out, "w").write(text)
    print(text)


if __name__ == "__main__":
    main()
