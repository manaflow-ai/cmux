# CmuxMetalList

One all-Metal list renderer for the cmux-next Mac sidebar and the iPhone Workspaces list (a prototype behind a
debug switch, `CMUX_METAL_LIST=1`, beside the current views; nothing here replaces them yet). The design is the
Metal agent transcript's (`CmuxMetalTranscript`, branch `feat-cmux-next-metal-transcript`): glyphs rasterized once
into an atlas, every frame one instanced draw, a display link that runs only while something changes. Files copied
from it carry a one-line source note so a later change can fold both into one shared text package.

## Design

- **Model** (`CmuxMetalListCore/ListRow.swift`): a snapshot of sections (optional header row, rows, collapsed)
  of rows with stable ids and immutable host content. Every change is a new snapshot; identity is the id.
- **Presenter** (`ListRowPresenter.swift`): the host's only drawing code. It turns one row into primitives with a
  `ListDisplayBuilder` and returns the row's height. It may run on a background queue.
- **Primitives** (`ListDisplay.swift`): rounded rects (fill, inside border), soft shadows, CoreText glyph runs
  (`ListText.swift`: the platform's shaping, kerning, font fallback and tail truncation with U+2026), SF Symbols as
  tinted masks, host images, spinners, badges, separators, clip rects with leading or trailing fades, named text
  frames (rename overlays) and named hit regions. A row's laid-out primitives (`ListRowDisplay`) are cached by
  `(id, contentHash, width, scale, appearance, state)`; only rows whose key changes lay out again.
- **Virtualization** (`ListHeightIndex.swift`, `ListLayoutEngine.swift`): a Fenwick tree of row heights; the
  rows at any offset and any row's top are O(log n), so a frame's cost does not grow with the list. Rows not laid
  out yet use the presenter's estimate; the background lays out two screens ahead (nearest first); a frame lays out
  on the main thread only a row it is about to show that the background has not reached (`syncLayouts`). A frame
  never draws a shown row without its display (`blankRows`, counted and asserted 0). When estimates above the
  viewport turn exact, the first visible row stays still (anchoring).
- **Motion** (`ListMotion.swift`): springs (SwiftUI's response/damping or CA's stiffness/damping, stepped at up
  to 480 Hz, deterministic from the frame clock) and Bézier timing curves. On each snapshot the engine runs FLIP:
  rows on screen start where they were drawn and spring to their new slots (reorder, pin, collapse, the drag gap);
  new rows fade and slide in; removed rows fade out where they were. Primitives with a `ListTag` animate between two
  layouts of their row (a chevron's rotation, a badge's appearance, text moving aside). Selection highlights spring
  between rows; hover highlights fade. Reduce Motion turns movement into jumps and fades.
- **Drag** (`ListDrag.swift`): a lifted row drawn on top with a scale and a shadow, a gap opening at the target
  slot (springing neighbours), proposals computed on the layout without the dragged row (so the gap never moves the
  proposal under a still pointer), host rules for group boundaries (`listValidateDrop` accepts, redirects or
  refuses), quadratic autoscroll near the edges, and a settle from the drop point into the new slot.
- **Renderer** (`CmuxMetalList/ListRenderer.swift`, `ListShaders.swift`, `ListGlyphAtlas.swift`): one pipeline of
  instanced quads compiled from source (coverage glyph, colour glyph, rounded rect, image, tinted mask, soft shadow,
  spinner arc), each with a clip rect, a fade band and a rotation, in one draw call. Glyphs are keyed by font, glyph,
  quarter-pixel x and ink polarity (the Mac's font smoothing weighs dark-on-light ink as AppKit does); symbols and
  host images share the colour atlas. Triple-buffered; presented times come from `MTLDrawable.presentedTime`.
- **Hosts**: `MetalListView` is an NSView (CAMetalLayer backing; wheel and trackpad with the system's momentum and
  a rubber band in `ListScroller`; hover; context menus; double click to rename through a native NSTextField the
  host overlays; VoiceOver as an outline of row elements with actions and custom rotors) and a UIView (CAMetalLayer
  under a transparent UIScrollView for UIKit's physics; context menus with a per-row preview rendered offscreen;
  long press and move to drag; UIAccessibilityElements with rotors; Dynamic Type relayout). Neither takes focus by
  itself.

## Presenter API in one example

```swift
final class SidebarPresenter: ListRowPresenter {
    let titleFont = NSFont.systemFont(ofSize: 13) as CTFont
    func layout(_ row: ListRow, into b: inout ListDisplayBuilder) -> CGFloat {
        let ws = row.content(as: WorkspaceRow.self)!
        b.symbol(ListSymbol("chevron.down", pointSize: 9), in: CGRect(x: 8, y: 9, width: 10, height: 10),
                 tint: secondary, rotation: ws.collapsed ? -.pi / 2 : 0, tag: "chevron")
        b.clip(CGRect(x: 30, y: 0, width: b.width - 42, height: 28), fadeTrailing: b.context.state.contains(.hovered) ? 18 : 0) { b in
            b.text(ws.title, font: titleFont, color: primary, in: CGRect(x: 30, y: 6, width: b.width - 42, height: 16), name: "title")
        }
        if ws.unread > 0 {
            b.badge("\(ws.unread)", font: badgeFont, textColor: .white, fill: accent, trailingX: b.width - 12,
                    centerY: 14, height: 16, tag: "unread")
        }
        return 28
    }
}
let list = MetalListView(presenter: SidebarPresenter())!
list.apply(snapshot, animated: true)
```

`ListFixturePresenter` (in `CmuxMetalListCore`) is a complete worked example over `ListFixture`. The platform lanes'
notes: `~/Development/reports/metal-sidebar/msb-metal-core-api.md`.

## Debug switch and bench

| Variable | Effect |
| --- | --- |
| `CMUX_METAL_LIST=1` | the hosts' apps draw their lists with this package (read by the app lanes) |
| `CMUX_METAL_LIST_DEBUG=1` | row bounds over the list: shown rows magenta, rows fading out orange, the lifted row blue |

`ListSurface.beginPhase()` / `endPhase(into:refreshInterval:)` fill a `ListBenchRecord` (the shared bench record in
`CmuxMetalListCore`): presented-frame intervals, hitches, main-thread CPU per frame, blank frames and counters (GPU
time, rows laid out, synchronous layouts, background layouts, visited rows, quads).

## Tests

`swift test` runs nowhere locally (fleet only):
`cmux-ci run --class light --script scripts/ci/package-test-lane.sh --ref SHA --arg=suite --arg=Packages/Shared/CmuxMetalList --arg=ListEngineTests,ListHeightIndexTests,ListMotionTests,ListDragTests,ListRenderTests,MacListViewTests,ListFixtureTests,ListCacheTests`.

- `ListEngineTests`: n50 and n5000 lay out and visit the same number of rows; the viewport is covered with no gaps
  or blank rows while scrolling; background layout lands ahead; one changed row lays out once; anchoring on
  inserts above.
- `ListMotionTests`: springs settle on target within a few responses without overshoot when critically damped;
  timing curves; reorders start where rows were drawn; collapsing fades children and turns the chevron; a new badge
  fades in; the selection highlight travels.
- `ListDragTests`: regions, autoscroll ramp, drops across group boundaries redirected by host rules, refused drops.
- `ListRenderTests`: a row drawn by Metal against the same row drawn by CoreGraphics and CoreText at 2x and 3x
  (mean channel difference and the share of pixels more than 32/255 apart), smoothed Mac text, atlas key hashing,
  layout keys, the quad layout the shader reads, truncation, the bench record. The images go to
  `artifacts/metal-list/`; `Tests/CmuxMetalListTests/Golden/` holds goldens from the fleet, compared on the
  platform and OS release that made them (`golden.json`).
- `ListCacheTests`: least recently used eviction under the byte and count caps, what a frame uses is kept, host
  images stay under the surface's limits and come back from the provider.
- `MacListViewTests`: VoiceOver rows, rotors, actions, rename overlay frame and hidden title, no focus taking.
- `PhoneListViewTests` (iOS): the scroll view's content height, VoiceOver elements, rotors, actions, rename, no
  focus taking, symbol rasterization.

On an iPhone simulator the same tests run through CmuxMobileKit, since the package test lane is macOS only: a
branch that copies `Tests/CmuxMetalListTests/*.swift` into a `CmuxMetalListPhoneTests` test target of
`cmux-next-ios/CmuxMobileKit` (depending on both products) runs
`cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA --arg test
--arg only=CmuxMetalListPhoneTests --sim-features none`.

Text matches the platform's own drawing because the atlas rasterizes each glyph the way CoreGraphics' default
(subpixel-quantized) text drawing does: glyphs are binned by quarter pixel and drawn at the middle of their quarter
with quantization on, and a pen's pixel and quarter are computed in Double in CoreGraphics' order. When the render
test fails it prints a per-point map of the differing pixels and the best-fit shift (`METALLIST-MAP`,
`METALLIST-SHIFT`), since a failed fleet step returns no images.

## Known limits

- Text matches CoreGraphics exactly when a line starts on a pixel (the golden row at 2x and 3x: mean channel
  difference 0.018 and 0.013, max 12 and 20 of 255, no pixel more than 32 apart; every whole-pixel origin in the
  sweep). A line starting between pixels can put a glyph one quantization step off CoreGraphics' choice: measured
  on the fleet (macOS 26.7 and 27.2), 42 of 128 sub-pixel origins at 2x (worst mean 0.24, max 109) and 19 of 128 at
  3x (worst mean 0.30, max 197). Presenters place text on whole points, which are whole pixels.
- One line per text run: rows that wrap lay out their lines themselves (sidebar rows do not wrap).
- Images and symbols share one 2048 px colour atlas (images at most 256 px a side); when an atlas fills it starts
  over and the frame is built again. The host images behind it are a least-recently-drawn cache under
  `ListSurface.imageCacheLimits` (64 MB, 1,024 images by default); an evicted one comes back from
  `ListSurface.imageProvider` when a row draws it. `ListLRUCache` is the same cache for a host's own per-row pictures.
  The row display cache is bounded by `ListLayoutEngine.cacheLimit` (2,000 rows).
- The Mac's smoothed text is matched by rasterizing in the ink's polarity; text over a translucent material
  (transparent clear colour) cannot be smoothed exactly as AppKit does over an opaque background.
- Rows are laid out one at a time by the presenter; an expensive presenter is the host's cost (the background queue
  hides it for rows off screen).
- iOS drag uses a long press then a move; a still long press is the context menu's. Drag and drop between apps is
  not supported.
- Swift 5 language mode for the prototype; the core has no AppKit, UIKit or Metal.
