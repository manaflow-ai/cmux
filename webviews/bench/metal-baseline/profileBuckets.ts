// l10n-allow-file: benchmark output, not shipped UI.
// Where a WebContent process's main thread spends its time, from macOS `sample` output (1 ms samples): every
// sample's self frame goes to the innermost frame on its stack that names a category (text measurement inside
// layout is text measurement; DOM calls under script are DOM). Native WebKit frames only: JIT-compiled script
// shows as unsymbolicated `???` frames and reads as script.
export type Buckets = {
  thread: string;
  samples: number;
  buckets: Record<string, number>;
  topSelf: { frame: string; samples: number }[];
  topCategorized: Record<string, { frame: string; samples: number }[]>;
  otherThreads: { thread: string; busy: number }[];
};

const RULES: [string, RegExp][] = [
  ["idle", /mach_msg|__psynch_cvwait|__semwait|kevent|__workq_kernreturn|CFRunLoopServiceMachPort|__ulock_wait|__select|_pthread_cond_wait|semaphore_wait/],
  ["text measurement & shaping", /FontCascade|WidthIterator|ComplexTextController|TextUtil::|TextBreakIterator|LineBreaker|CTLine|CTRun|CTTypesetter|CTFont|TCFont|TFont::|OTL::|TRun|TStorageRange|GlyphBuffer|Font::|ubrk_|icu::|LazyLineBreakIterator|WebCore::Layout::TextOnlySimpleLineBuilder|InlineContentBreaker/],
  ["style recalc", /WebCore::Style::|Document::resolveStyle|Document::updateStyle|SelectorChecker|ElementRuleCollector|RuleSet|CSSSelector|StyleResolver|RenderStyle::|computedStyle|Style::Builder|StyleProperties|CSSValue|CSSPrimitiveValue|MatchedDeclarationsCache/],
  ["css parse", /CSSParser|CSSTokenizer|StyleSheetContents/],
  ["paint & compositing", /::paint|GraphicsContext|DisplayList|RenderLayerCompositor|RenderLayerBacking|GraphicsLayer|PlatformCALayer|RemoteLayerTree|TileController|TileGrid|RenderLayer::|Page::finalizeRenderingUpdate|CGContext|CGSImage|ImageBuffer|BitmapImage|ImageDecoder|ImageIO|CA::|LayerTreeContext|DrawingArea|RemoteRenderingBackend|ShareableBitmap|CGImage|vImage|argb32/],
  ["layout", /WebCore::Layout::|::layout\b|::layoutBlock|LocalFrameViewLayoutContext|RenderBlock|RenderBox::|RenderFlexibleBox|RenderGrid|LayoutIntegration|InlineFormattingContext|BlockFormattingContext|RenderElement::|RenderObject::|RenderTable|LineLayout|InlineItems|computeLogical|computePreferred|RenderText::|RenderTreeBuilder|RenderTreeUpdater|LegacyInline/],
  ["scroll & hit-testing", /ScrollingTree|ScrollingCoordinator|ScrollView|ScrollableArea|HitTest|EventHandler::|scrollTo|setScrollPosition/],
  ["html parse & dom building", /HTMLDocumentParser|HTMLTreeBuilder|HTMLTokenizer|HTMLConstructionSite|replaceChildrenWithFragment|createFragmentForInnerOuterHTML|Element::setInnerHTML/],
  ["js gc", /JSC::Heap|SlotVisitor|MarkedBlock|MarkedSpace|JSC::GC|JSC::Mark|IsoCellSet|JSC::Subspace|bmalloc|pas_|libpas|JSC::LocalAllocator|JSC::BlockDirectory|Gigacage|JSC::sweep|JSC::FreeList/],
  ["dom & bindings", /WebCore::JS[A-Z]|WebCore::Node::|ContainerNode|WebCore::Element::|WebCore::Text::|CharacterData|WebCore::Range|WebCore::Document::|MutationObserver|NodeList|EventTarget|WebCore::Attr|DOMTokenList|StyledElement|HTMLElement|ResizeObserver|IntersectionObserver|WebCore::Event|WebCore::.*Observer/],
  ["js", /JSC::|llint_|vmEntryToJavaScript|JavaScriptCore|^\?\?\?|Yarr::|JSONParse/],
];
const categoryOf = (frame: string) => RULES.find(([, rule]) => rule.test(frame))?.[0];

type Node = { name: string; count: number; depth: number; children: Node[] };

/// Buckets of `text` (a `sample` report) for its main thread.
export function bucketSample(text: string): Buckets {
  const lines = text.split("\n");
  const start = lines.findIndex((line) => line.startsWith("Call graph:"));
  const threads: Node[] = [];
  const stack: Node[] = [];
  for (let at = start + 1; at < lines.length; at++) {
    const line = lines[at]!;
    if (!line.trim()) {
      if (lines[at + 1]?.startsWith("Total number")) break;
      continue;
    }
    const match = line.match(/^([\s+!:|]*)(\d+)\s+(.*)$/);
    if (!match) continue;
    const depth = match[1]!.length;
    const name = match[3]!.replace(/\s+\(in [^)]*\).*$/, "").replace(/\s+\[0x[0-9a-f,]+\]$/, "").trim();
    const node: Node = { name, count: Number(match[2]), depth, children: [] };
    while (stack.length && stack.at(-1)!.depth >= depth) stack.pop();
    if (stack.length) stack.at(-1)!.children.push(node);
    else threads.push(node);
    stack.push(node);
  }
  const main = threads.find((t) => t.name.includes("com.apple.main-thread")) ?? threads[0];
  const buckets: Record<string, number> = {};
  const self = new Map<string, number>();
  const categorized = new Map<string, Map<string, number>>();
  const walk = (node: Node, category: string | undefined, path: string) => {
    const own = categoryOf(node.name);
    const here = own ?? category;
    const childSum = node.children.reduce((sum, child) => sum + child.count, 0);
    const mine = node.count - childSum;
    if (mine > 0) {
      // An idle wait anywhere under a category is idle, not that category.
      const bucket = own === "idle" ? "idle" : (here ?? "other");
      buckets[bucket] = (buckets[bucket] ?? 0) + mine;
      self.set(node.name, (self.get(node.name) ?? 0) + mine);
      const named = categorized.get(bucket) ?? new Map<string, number>();
      categorized.set(bucket, named);
      named.set(node.name, (named.get(node.name) ?? 0) + mine);
    }
    for (const child of node.children) walk(child, here, path);
  };
  if (main) for (const child of main.children) walk(child, undefined, "");
  const top = (map: Map<string, number>, n: number) =>
    [...map]
      .sort((a, b) => b[1] - a[1])
      .slice(0, n)
      .map(([frame, samples]) => ({ frame: frame.slice(0, 160), samples }));
  const busyOf = (node: Node): number => {
    let idle = 0;
    const visit = (n: Node) => {
      const own = n.count - n.children.reduce((s, c) => s + c.count, 0);
      if (own > 0 && categoryOf(n.name) === "idle") idle += own;
      n.children.forEach(visit);
    };
    visit(node);
    return node.count - idle;
  };
  return {
    thread: main?.name.slice(0, 120) ?? "",
    samples: main?.count ?? 0,
    buckets,
    topSelf: top(new Map([...self].filter(([name]) => categoryOf(name) !== "idle")), 30),
    topCategorized: Object.fromEntries([...categorized].filter(([k]) => k !== "idle").map(([k, v]) => [k, top(v, 8)])),
    otherThreads: threads
      .filter((t) => t !== main)
      .map((t) => ({ thread: t.name.slice(0, 100), busy: busyOf(t) }))
      .filter((t) => t.busy > 20)
      .sort((a, b) => b.busy - a.busy)
      .slice(0, 10),
  };
}

if (import.meta.main) console.log(JSON.stringify(bucketSample(await Bun.file(process.argv[2]!).text()), null, 1));
