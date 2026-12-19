# CmuxMetalTranscript

One Metal agent-chat transcript for the Mac and iPhone apps. A prototype behind a debug switch
(`CMUX_METAL_TRANSCRIPT=1` and the debug screens below), beside the current views: the React pane on the Mac
(the chat UI stays React, `.github/language-boundaries.toml`) and the UIKit list on the phone. Nothing here
replaces either.

## Why a Metal transcript

The Mac pane lays out and paints every transcript row through WebKit (style, layout, paint, compositing of DOM
rows, React reconciliation, markdown and highlighting in JS). The phone's list sizes and configures UIKit cells
with TextKit. Both do per-row work proportional to what changes, and both fall behind when rows arrive faster
than a frame (streaming) or when a fling outruns cell preparation (blank bands, hitches). Here a frame's CPU work
is a copy of cached glyph positions and one atlas lookup per glyph, and everything else happens once per block.

## Design

- **Document** (`CmuxMetalTranscriptCore/TranscriptDocument.swift`): items → blocks. A block is a paragraph,
  heading, list item, quote, table, rule, image, tool header, or one line of a code fence, tool output or diff.
  Blocks are byte ranges into each item's UTF-8 (`[UInt8]`), 24 bytes each: a 100 MB answer is never one Swift
  `String`, and a 200,000-line fence lays out only the lines on screen. The scanner
  (`BlockScanner.swift`) is one memchr-driven pass; a streamed answer re-scans from its last block only, resuming
  inside an open fence.
- **Virtualization** (`HeightIndex.swift`): a Fenwick tree of block heights. The top of any block, the block at
  any offset, and a height change are each O(log n). Nothing walks the blocks above the viewport.
- **Layout** (`BlockLayout.swift`): CoreText (`CTTypesetter`) per block, so line breaking, bidi, ligatures and
  font fallback (emoji, CJK) are the system's. Blocks not laid out yet use an estimate from their byte and line
  counts. A background queue lays out the two screens above and below the viewport, nearest first; a frame lays
  out on the main thread only a visible block the background has not reached (counted as `syncLayouts`).
- **Anchoring** (`TranscriptViewport.swift`): when a block above the reading position changes height (estimate
  replaced, width change), the offset moves by the same amount, so what the reader looks at stays put. A reader at
  the bottom follows a streaming answer; a reader who scrolled up keeps their place.
- **Glyph atlas** (`GlyphAtlas.swift`): CoreText rasterizes each glyph once, at the screen's scale and one of four
  quarter-pixel x offsets, into a one-channel coverage atlas (text) or a BGRA atlas (color emoji), packed in
  shelves. This is the design of a terminal renderer's atlas (Ghostty keeps grayscale and color atlases the same
  way); Ghostty's own atlas lives inside libghostty's renderer and is not exposed through its C API, so it is not
  reused directly.
- **Renderer** (`TranscriptRenderer.swift`, `TranscriptShaders.swift`): one pipeline of instanced quads (coverage
  glyph, color glyph, rounded rectangle by signed distance, image), one draw call for all rectangles and glyphs,
  one more per visible image. Positions stay in `Double` until they are relative to the viewport, so a
  25-million-point document keeps sub-pixel precision. Triple-buffered; the shader compiles from source at
  startup (no metallib build step on either platform).
- **Frame loop**: a display link at up to 120 Hz that draws only when something changed and pauses after a few
  idle frames (an idle transcript costs no CPU). The Mac scrolls from wheel and trackpad events with the
  system's momentum; the phone puts a transparent `UIScrollView` over the Metal layer, so physics, rubber band,
  status-bar tap and VoiceOver scrolling are UIKit's.
- **Selection and copy**: positions are (block, UTF-16 index); hit tests go through the block's `CTLine`s. Mac:
  drag, double-click word, triple-click block, Cmd-C, Select All. Phone: long press selects the block and shows
  the edit menu's Copy. Copy joins blocks with newlines and items with a blank line.
- **Links**: `[text](url)` and bare http(s) links, only http, https and mailto (message text is untrusted). Click
  or tap opens them through the host's `onOpenLink`.
- **Accessibility**: one element per visible item ("You: …", "Agent: Tool call, …"), with its frame, rebuilt
  after each frame; links mark the element's traits on the phone; VoiceOver's scroll pages the transcript.
- **Composer**: untouched. The transcript is only the transcript; text input stays native.

## Debug switch and bench

| Variable | Effect |
| --- | --- |
| `CMUX_METAL_TRANSCRIPT=1` | agent chats show the Metal transcript (beside the pane on the Mac, in place of the list on the phone) |
| `CMUX_METAL_TRANSCRIPT_FIXTURE=mixed-10k` | open the debug screen on a fixture |
| `CMUX_METAL_TRANSCRIPT_FIXTURE_SIZE=N` | size for `markdown-huge` (bytes), `diff-huge` and `code-huge` (lines) |
| `CMUX_METAL_TRANSCRIPT_BENCH=mixed-1k,mixed-10k,mixed-100k,markdown-huge,diff-huge,code-huge` | run the bench, print `METALBENCH {json}` lines |
| `CMUX_METAL_TRANSCRIPT_BENCH_OUT=/path.json` | the Mac's results file (phone: `Documents/metal-bench.json`) |
| `CMUX_METAL_TRANSCRIPT_SCREEN=LG HDR 4K` | the Mac screen the debug window opens on (it never takes focus) |
| `CMUX_METAL_TRANSCRIPT_APPEARANCE=light` or `dark` | force an appearance |

The bench (`MetalTranscriptBench.swift`) runs, per fixture: open (time to first frame), a fling bottom to top and
back, streaming at 30 chunks a second, a firehose (2 KB a frame), and a reader 1.5 screens up while the answer
streams (anchor drift). Frame numbers are presented-frame intervals (`MTLDrawable.presentedTime`): what reaches
the screen, not what the CPU spent. CPU and GPU per frame are reported beside them.

Fixtures: `Fixtures/transcript_fixtures.py` (the old views' benches load its JSONL) and its Swift port
`TranscriptFixtures.swift` emit the same bytes; `fixturesMatchThePythonGenerator` checks the hashes.

## Known limits of the prototype

- Images draw a placeholder unless the host hands the surface a `CGImage` (`setImage(_:forItemID:)`).
- Phone selection is whole-block (no drag handles); the Mac has no find-in-transcript yet.
- Tables are monospaced text, not a grid; long code lines wrap rather than scroll sideways.
- Inline markdown covers code, strong, emphasis, strikethrough, links and bare links; no nested lists beyond
  indentation depth, no HTML, no math.
- The accessibility labels ("You", "Agent", "Tool call") are English: localize before this ships.
- Swift 5 language mode for the prototype; the core has no AppKit, UIKit or Metal so it can move to Rust once the
  phone can link a new crate before merge (today `CmuxMobileFFI` is a pinned release cut after merge).
