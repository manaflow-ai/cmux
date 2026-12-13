# cmux iPhone design system: the Prompt brand

Status: proposal, behind Developer > Switches > Design System (`devswitch.design.brand`, `today` | `prompt`).
Code: `CmuxMobileKit/Sources/CmuxMobileDesign/Brand/` (`CmuxBrand` tokens, `CmuxCursorMark`, `CmuxPromptChevron`).

## The idea

**The chevron is where you speak. The cursor is where an agent is alive.**

Claude has the spark and a warm palette. ChatGPT has the dot and almost no color. Each looks simple, and each is
hard to copy because its one element works as a system, not as a decoration. cmux already owns two such
elements: the chevron in its app icon (a terminal prompt, `>`) and the thing every terminal has, the block
cursor. The Prompt brand gives each one a single job and spends color nowhere else:

- The **cmux chevron** marks a place where you can type to an agent: the composer's draft line.
- The **block cursor** marks an agent at work. One agent is one block. Several agents in one workspace split the
  block into panes, the way cmux splits a window (2: side by side; 3: one tall and two stacked; 4: a 2 by 2 grid).
  Each pane takes its agent's state: **blue and blinking** at work, **solid attention** when it waits for you,
  **hollow** when it is done.
- Everything else stays as sleek as the app is today: true black and white chrome, SF Pro, glass only on controls.

Copying the look takes more than a hex value. You need the cursor grammar (states, pane splits, one clock), the
discipline of color only on live things, and the chevron.

## Rules

1. Color means life. cmux Blue appears only on a working cursor, the prompt chevron and the caret. Attention
   yellow appears only on a waiting cursor. Chrome, icons and text are ink.
2. One clock. Every cursor blinks in phase with the wall clock at half the shared spinner period
   (`CmuxSpinnerPeriod`, 2 s), so a screen of working rows blinks as one. Reduce Motion: no blink.
3. Mono for machine facts. A branch, a folder, a model, a slash command, a time: SF Mono. Words people read: SF Pro.
   Never a serif.
4. The gradient belongs to the mark. The icon's cyan to violet gradient may fill the chevron mark (Settings'
   footer, empty states, launch) and nothing else: no gradient surfaces, buttons or text.
5. One exception to rule 1: system switches stay green. A switch's on color is the system's meaning, and an ink
   switch loses its knob in dark mode (white on white).
6. Panes, not cards. Hairline seams (0.5 pt) and raised fills separate things. No shadows in content.

## Tokens

### Color (dark / light)

| Token | Dark | Light | Use |
| --- | --- | --- | --- |
| ground | `#000000` | `#FFFFFF` | page |
| raised | `#141416` | `#F4F4F6` | tiles, grouped fills |
| bubble | `#1E1F23` | `#EEEFF2` | the person's message |
| seam | `#FFFFFF` 12% | `#000000` 10% | hairlines |
| ink / ink2 / ink3 | `#FFFFFF` / `#EBEBF5` 62% / 32% | `#0A0A0B` / `#3C3C43` 68% / 34% | text strengths |
| signal (cmux Blue) | `#0091FF` (6.5:1 on ground) | `#0073D9` (4.7:1) | working cursor, chevron, caret |
| attention | `#FFD60A` (14.9:1) | `#C27C00` (3.4:1, a mark without text) | waiting cursor |
| done | ink2 | ink2 | hollow cursor outline |
| icon gradient | `#12C7F5` to `#2D8CFF` to `#6C5CFF` | same | the chevron mark only |

cmux Blue is the web's `--cmux-product-blue`; attention is the Mac's `StatusDotHue` attention yellow (a gold in
light, which keeps the hue and clears 3:1). The Mac's default accent stays neutral, and so does the phone's chrome.

### Type (all Dynamic Type)

| Role | Style |
| --- | --- |
| display | Large Title, bold (navigation titles) |
| title | Title 3, semibold (sheets) |
| rowTitle | Body, semibold |
| body | Body (chat prose) |
| line | Subheadline (a row's second line) |
| machine | Subheadline, SF Mono (branch, folder, model, command) |
| stamp | Footnote, SF Mono (times, version) |
| label | Caption, SF Mono, medium, upper case, tracking 0.8 (section labels) |

### Space, radius, icons, motion

- Space: 4 pt grid: 2, 4, 8, 12, 16, 20 (side margin), 24, 32.
- Radius: cursor 14% of its height; key 8; tile 14; card 18; composer 24 (a capsule at rest).
- Icons: SF Symbols, monochrome ink, regular weight; tiles 22 pt. The only custom glyphs are the chevron and the
  cursor. `chevron.right` stays the system's disclosure; the cmux chevron is never a disclosure.
- Motion: the Mac's motion scale: 120 / 180 / 240 ms springs with no overshoot; cursor blink 1.0 s (on about 42%,
  eased fall, dim, eased rise), floor 35% opacity: a pulse, never gone.

## Where it applies (behind the switch)

| Screen | Today | Prompt |
| --- | --- | --- |
| Workspaces | spinner, yellow dot, filled dot | cursor panes per agent; mono section labels, branches and times |
| Agent chat | spinner on the working row; gray bubble | blinking cursor where the reply starts; deeper bubble |
| Composer | plain placeholder and caret | cmux chevron leads the draft; blue caret |
| + menu | system menu | sheet: Camera / Photos / Files tiles, Plan Mode, Permission Mode, `/commands` in mono |
| Settings | system headers, plain version | mono section labels; the cmux mark before the version |

## Directions considered

- **A. Prompt** (recommended): above.
- **B. Signal**: the icon's gradient as a thin live line on the active surface (composer edge, active row), glass
  tinted blue. Recognizable, but it is the generic gradient move, and it competes with content and with the
  sleek monochrome chrome.
- **C. Grid**: a TUI look: SF Mono everywhere, box-drawing seams, square corners, tmux-style active pane borders.
  The most distinctive, but cold and hard to read at large Dynamic Type sizes. Its pane split survives in
  Prompt's cursor.

## Limits of the switch

The switch applies live to everything SwiftUI draws. The person's bubbles in the native chat rows and the send
flight are UIKit drawings that resolve their color when laid out, so they take the new bubble color the next time
the chat lays out (reopen it).
