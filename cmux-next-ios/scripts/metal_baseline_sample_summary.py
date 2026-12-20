#!/usr/bin/env python3
"""Where the old iPhone transcript spends its time (metal-baseline-ios.sh): summarize a macOS `sample` call graph of the
simulator app (metal-baseline-sample-on-host.sh) by main-thread self time per function, binary and category, the app's
functions inclusive, and busy time off the main thread. Idle waits (mach_msg2_trap, kevent_id, ...) are not busy.

    python3 -I metal_baseline_sample_summary.py SAMPLE.txt [OUT.json]

Counts are samples (1 ms apart when sample keeps up; under load fewer)."""
import json
import re
import sys
from collections import Counter

# Categories: the first whose key appears among a sample's 40 innermost frames.
CATS = [
    ("markdown parse", ["MarkdownStreamParse", "MarkdownDocument", "MarkdownStreamTail", "CmuxMobileMarkdown.Markdown", "swift_markdown", "cmark"]),
    ("syntax highlight", ["SyntaxHighlighter", "Highlight"]),
    ("native row layout (ChatNativeLayout, measured off main)", ["ChatNativeLayout", "ChatNativeLayouts", "NativeMarkdown"]),
    ("cell configure (configureNative, ChatNativeRowCell)", ["configureNative", "ChatNativeRowCell", "ChatRowView", "cellForItem", "dequeueReusableCell"]),
    ("transcript rows build (ChatTranscriptBuilder, reload)", ["ChatTranscriptBuilder", "ChatTranscriptList.reload", "ChatTurnRows", "TurnDisplay", "MacTurnFold"]),
    ("list apply / diff (steady list, layout items)", ["ChatSteady", "ChatListLength", "ChatLayoutCache", "apply(", "TGList", "NSDiffableDataSource", "performBatchUpdates", "_UICollectionViewUpdate", "UICollectionViewDiffable"]),
    ("store / hub (records -> turns)", ["AgentChatStore", "AcpmuxHub", "AcpmuxSessionSource", "JSONValue", "JSONDecoder", "JSONEncoder", "StressCodexMac", "StressTranscriptFixture"]),
    ("SwiftUI", ["SwiftUI", "AttributeGraph", "UIHosting"]),
    ("TextKit / CoreText measure+draw", ["CoreText", "TextKit", "NSLayoutManager", "NSTextLayout", "NSAttributedString", "boundingRect", "CTFramesetter", "CTLine", "CTRun", "TFont", "TLine", "TRun", "UIFoundation", "NSStringDrawing"]),
    ("UIKit layout (layoutSubviews, Auto Layout)", ["layoutSubviews", "layoutIfNeeded", "_layoutSublayersOfLayer", "updateConstraints", "systemLayoutSizeFitting", "NSISEngine", "_UIView", "UICollectionView", "UIScrollView"]),
    ("Core Animation commit / render", ["CA::", "QuartzCore", "CoreAnimation", "CABackingStore", "CGContext", "CoreGraphics", "RenderBox", "drawRect", "draw(_:"]),
]


def category(frames):
    names = " | ".join(f[0] for f in frames[:40])
    for cat, keys in CATS:
        if any(k in names for k in keys):
            return cat
    leaf = frames[0][1] if frames else ""
    return "other (" + (leaf or "?") + ")"


line_re = re.compile(r"^([ +!:|]*)(\d+)\s+(.*?)\s+\(in ([^)]+)\)")
head_re = re.compile(r"^ {4}(\d+) (Thread_\d+.*)$")
path, out = sys.argv[1], (sys.argv[2] if len(sys.argv) > 2 else None)
threads, nodes, cur = Counter(), [], None
in_graph = False
for raw in open(path, errors="replace"):
    line = raw.rstrip("\n")
    if line.startswith("Call graph:"):
        in_graph = True
        continue
    if not in_graph:
        continue
    if line.startswith("Total number in stack") or line.startswith("Sort by top of stack") or line.startswith("Binary Images"):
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
main = [n for n in nodes if n[0] == main_name]
self_fn, self_bin, incl_fn, cats = Counter(), Counter(), Counter(), Counter()
from collections import defaultdict
cat_fn = defaultdict(Counter)
stack = []  # (depth, name, binary, count, childsum)


def pop_to(depth):
    while stack and stack[-1][0] >= depth:
        d, name, binary, count, child = stack.pop()
        s = count - child
        if s > 0:
            frames = [(name, binary)] + [(x[1], x[2]) for x in reversed(stack)]
            self_fn[name[:160]] += s
            self_bin[binary] += s
            c = category(frames)
            cats[c] += s
            cat_fn[c][name[:100]] += s


for _, depth, count, name, binary in main:
    pop_to(depth)
    if stack:
        stack[-1][4] += count
    if ("CmuxMobile" in binary or "CmuxMobile" in name) and all(x[1] != name for x in stack):
        incl_fn[name[:160]] += count
    stack.append([depth, name, binary, count, 0])
pop_to(-1)
total = threads.get(main_name, 0)
result = {
    "file": path, "mainThreadSamplesMs": total,
    "threadsMs": dict(threads.most_common(10)),
    "categoriesMainMs": dict(cats.most_common(20)),
    "selfMainTop": self_fn.most_common(25),
    "categoryTopSelf": {c: cat_fn[c].most_common(6) for c, _ in cats.most_common(9)},
    "selfMainByBinary": self_bin.most_common(15),
    "inclusiveAppFunctionsMain": incl_fn.most_common(50),
}
IDLE = ("mach_msg2_trap", "__psynch_cvwait", "__workq_kernreturn", "kevent_id", "__semwait_signal", "semaphore_wait_trap",
        "__ulock_wait", "__ulock_wait2", "kevent", "kevent64", "__select", "start_wqthread", "thread_start")
off = Counter()
off_fn = Counter()
for t in threads:
    if t == main_name:
        continue
    st = []
    def popto(depth):
        while st and st[-1][0] >= depth:
            d, name, binary, count, child = st.pop()
            s_ = count - child
            if s_ > 0 and name not in IDLE:
                frames = [(name, binary)] + [(x[1], x[2]) for x in reversed(st)]
                off[category(frames)] += s_
                off_fn[name[:100]] += s_
    for _, depth, count, name, binary in (n for n in nodes if n[0] == t):
        popto(depth)
        if st:
            st[-1][4] += count
        st.append([depth, name, binary, count, 0])
    popto(-1)
result["mainBusyMs"] = total - sum(v for k, v in self_fn.items() if k in IDLE)
result["offMainBusyCategoriesMs"] = dict(off.most_common(12))
result["offMainBusyTopSelf"] = off_fn.most_common(15)
text = json.dumps(result, indent=1)
if out:
    open(out, "w").write(text)
print(text)
