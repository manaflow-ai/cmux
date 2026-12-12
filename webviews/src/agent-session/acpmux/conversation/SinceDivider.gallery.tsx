// l10n-allow-file: gallery fixtures (sample recaps and replies), not shipped UI.
// The unread marker's looks (SinceDivider.tsx, sinceLook.experiment.ts; design/transcript-overlays.md),
// each between the reply the person had seen and the next turn's "Worked for" line, which came while
// they were away. None takes height: the rows sit where they sit with no line at all (the
// `no-line` variant). In three themes: light,
// dark, and a dark theme over a background image (the pane's glass over a wallpaper). The palettes
// stand in for what the app's applyTheme sets (--cmux-app-* from cmux-theme-tokens app_theme.rs):
// the component reads only those tokens. References: chat apps' unread line (a rule with a NEW
// tag at its end), their "N new messages since" bar, and the accent "New" line with a "New messages"
// pill; the terminal chat's "157 new messages" rule, a hairline broken by a centered muted count
// (Leo, 2026-11-15: "we needto properly do somthing like this in the gui somehow"); the glass of Jump to latest (cmux-design-references cmux-next/live/
// transcript-jump-to-latest-glass-too-transparent). The whole pane with the jump pair is
// agent-pane.unread-marker.
import type React from "react";
import { componentEntry } from "../../../gallery/format";
import wallpaper from "../../../gallery/fixtures/assets/liquid-glass-wallpaper.jpg?inline";
import { SinceDivider, UnreadBanner, type SinceLook } from "./SinceDivider";
import type { UnreadBannerMode } from "./unreadState";

type Theme = "light" | "dark" | "image";
type Part = "line" | "banner";

// Apple System Colors, the app's default theme pair (gallery/theme/ghostty DEFAULT_*_THEME).
const THEMES: Record<Theme, React.CSSProperties> = {
  light: {
    "--agent-text": "#1d1d1f",
    "--agent-muted": "rgba(29, 29, 31, 0.6)",
    "--agent-page-bg": "#ffffff",
    "--cmux-app-accent": "#007aff",
    "--cmux-app-on-accent": "#ffffff",
    "--cmux-app-accent-text": "#0068d9",
    colorScheme: "light",
    background: "#ffffff",
  } as React.CSSProperties,
  dark: {
    "--agent-text": "#f2f2f7",
    "--agent-muted": "rgba(242, 242, 247, 0.62)",
    "--agent-page-bg": "#1c1c1e",
    "--cmux-app-accent": "#0a84ff",
    "--cmux-app-on-accent": "#ffffff",
    "--cmux-app-accent-text": "#4ea1ff",
    colorScheme: "dark",
    background: "#1c1c1e",
  } as React.CSSProperties,
  image: {
    "--agent-text": "#f2f2f7",
    "--agent-muted": "rgba(242, 242, 247, 0.7)",
    "--agent-page-bg": "rgba(28, 28, 30, 0.35)",
    "--cmux-app-accent": "#0a84ff",
    "--cmux-app-on-accent": "#ffffff",
    "--cmux-app-accent-text": "#6cb2ff",
    colorScheme: "dark",
    background: `url("${wallpaper}") center / cover`,
  } as React.CSSProperties,
};

const RECAP =
  "The parser in foo.rs now tolerates missing fields and its tests pass. Next: run the fuzz corpus and open the PR.";
const RECAP_POINTS =
  "• I'm working through your overdue asks by fixing and landing their PRs myself, with helpers, and splitting the list with another agent.\n• Next I'm waiting on the VM image rebuild to confirm your bypass change let its push through.";
/// The recap-and-line looks compared for Leo, 2026-12-03: "the recap thing and what's new line
/// conflict". Each is CSS over the shipped look (unread.css, B over a recap: the card's ring lit,
/// "New" above its top end), scoped to its stage; `before` is the look that collided.
type RecapAlt = "before" | "gap" | "edge" | "hidden";
const W = '[data-recap-alt] .cv-since[data-look="worked"][data-recap]';
const PLAIN_RING = `${W} .cv-recap[data-look="card"] { box-shadow: inset 0 0 0 1px var(--ds-surface-card-line) !important; }`;
const RULE_BACK = `${W} .cv-since__rule { visibility: visible !important; }`;
const RECAP_ALTS: Record<RecapAlt, string> = {
  // The mark on the card's top edge, "New" hung inside the card's top end, over its × and its text.
  before: `${PLAIN_RING} ${RULE_BACK}
    ${W} .cv-since__menu { translate: 0 -1px !important; }
    ${W} .cv-since__line { position: static !important; align-items: flex-start; }
    ${W} .cv-since__tag { position: static !important; margin-top: var(--ds-space-1); }`,
  // The whole mark on its own line, centred in the gap above the card; the card stays plain.
  gap: `${PLAIN_RING} ${RULE_BACK}
    ${W} .cv-since__menu { top: calc(var(--ds-space-3) * -1) !important; translate: 0 -50% !important; height: var(--ds-control-row) !important; }
    ${W} .cv-since__line { position: static !important; height: 100% !important; align-items: center; }
    ${W} .cv-since__tag { position: static !important; }`,
  // The accent rule on the card's top edge, "New" above its end; the rule runs past the rounded corners.
  edge: `${PLAIN_RING} ${RULE_BACK}`,
  // The recap wins: no mark over a recap, the card alone says what is new.
  hidden: `${PLAIN_RING} ${W} .cv-since__menu { display: none !important; }`,
};

// 3:42 PM today, so the banner says "since 3:42 PM" in every capture.
const FIRST_NEW = new Date(new Date().setHours(15, 42, 0, 0)).getTime();

function Reply({ text }: { text: string }) {
  return <p style={{ margin: 0, color: "var(--agent-text)", lineHeight: "20px" }}>{text}</p>;
}

/// The new turn's "Worked for" line, drawn with the transcript's own classes (conversation.css), the
/// toggle's included: its divider sits a foot gap under its words, and the mark must light that
/// divider, not draw its own over the words' bottom (manaflow-ai/cmux#51002).
function Worked({ tokens = false }: { tokens?: boolean }) {
  return (
    <div className="cv-worked has-divider is-toggle" style={{ color: "var(--agent-muted)" }}>
      <span className="cv-worked__label">{tokens ? "Worked for 4m 12s" : "Worked for 31s"}</span>
      {tokens && (
        <span className="cv-worked__count">
          <span aria-hidden="true">·</span>
          <span className="cv-worked__tokens">679.9K tokens</span>
        </span>
      )}
    </div>
  );
}

type Props = {
  part: Part;
  theme: Theme;
  look?: SinceLook;
  read?: boolean;
  recap?: boolean;
  mode?: UnreadBannerMode;
  /// No line at all: the rows' places every look must keep.
  none?: boolean;
  /// The next row is the running turn's "Working for" line (row kind `working`), not a finished one.
  working?: boolean;
  /// Between two one-line rows that stand flush (no gap), not over a turn gap (Leo's 2026-11-22 shot).
  steps?: boolean;
  /// The column's width in px: an ultra narrow pane, where "New" shrinks and then fades.
  column?: number;
  /// The messages under the line ("157 new messages"); 0 for a line not counted yet ("New").
  count?: number;
  /// The next row is a "Background task finished" line, no Worked for divider: the mark draws its own
  /// rule, centred in the gap (manaflow-ai/cmux#51747).
  task?: boolean;
  /// The Worked for line carries its time and tokens, the widest it gets: the tag must keep off it.
  tokens?: boolean;
  /// A recap-and-line look compared against the shipped one (RECAP_ALTS).
  recapAlt?: RecapAlt;
  /// The recap's text; two points by default when set, as Leo's screenshot had.
  recapText?: string;
};

/// A one-line activity row (conversation.css `--cv-tool-row-height`, the 22 pitch).
function Step({ text }: { text: string }) {
  return (
    <div
      className="acpmux-row"
      style={{
        position: "relative",
        height: "var(--cv-tool-row-height)",
        lineHeight: "var(--cv-tool-row-height)",
        color: "var(--agent-muted)",
        whiteSpace: "nowrap",
        overflow: "hidden",
        textOverflow: "ellipsis",
      }}
    >
      {text}
    </div>
  );
}

/// Three one-line rows, flush, the line on the boundary under the second (Leo, 2026-11-22: the line sat
/// under "Webview round-trip ... finished" and "New" floated on the next row, not on the line).
function StepLooks({ theme, look, column }: Pick<Props, "theme" | "look" | "column">) {
  return (
    <div className="acpmux-shell" style={{ ...THEMES[theme], padding: 16, minHeight: "100%" }}>
      <div style={{ width: column, display: "grid", alignContent: "start" }}>
        <Step text="Background task finished: Wait for after measurement job" />
        <Step text="Webview round-trip for Rust draft attachments  finished" />
        <div
          className="acpmux-row"
          style={
            {
              position: "relative",
              height: 0,
              minHeight: 0,
              paddingBottom: 0,
              // The transcript's row clips paint (`contain: layout paint`); a 0 px row would clip its mark.
              contain: "layout",
              "--cv-since-gap": "0px",
            } as React.CSSProperties
          }
        >
          <SinceDivider
            since={{ key: `gallery-steps-${theme}-${column ?? 0}:41`, seq: 41, turns: 1 }}
            look={look}
            read={false}
            dwellMs={60 * 60_000}
          />
        </div>
        <Step text="Sent a message, ran a command" />
      </div>
    </div>
  );
}

/// A "Background task finished" line (BackgroundTurnLine.tsx), the turn's tail: 8 px under the row
/// above (transcriptSpacing.ts), no divider of its own.
function TaskLine() {
  return (
    <p className="cv-task-line" style={{ margin: 0, color: "var(--agent-muted)", lineHeight: "20px" }}>
      Background task finished: Submit the fix build
    </p>
  );
}

/// The gap from the row above to a turn's tail line (transcriptSpacing.ts, "Lone system rows").
const TAIL_GAP = 8;

/// The gap between the seen turn and the next (the transcript's turn gap), which the line lies over.
const TURN_GAP = 32;

function UnreadLooks(props: Props) {
  if (props.steps) return <StepLooks theme={props.theme} look={props.look} column={props.column} />;
  return <TurnLooks {...props} />;
}

function TurnLooks({
  part,
  theme,
  look,
  read = false,
  recap = false,
  mode = "expanded",
  none = false,
  working = false,
  column,
  count = 157,
  task = false,
  tokens = false,
  recapAlt,
  recapText = RECAP,
}: Props) {
  const gap = task ? TAIL_GAP : TURN_GAP;
  return (
    <div
      className="acpmux-shell"
      data-recap-alt={recapAlt}
      // `alignContent: start`: the rows keep their own heights; a stretched grid gave the 0 px line
      // row the stage's spare height, which moved the mark off the Worked for line (#51002).
      style={{
        ...THEMES[theme],
        position: "relative",
        padding: 16,
        display: "grid",
        gap: 8,
        alignContent: "start",
        minHeight: "100%",
        ...(column !== undefined && { width: column }),
      }}
    >
      {recapAlt && <style>{RECAP_ALTS[recapAlt]}</style>}
      {part === "banner" && (
        <div className="acpmux-over-top" data-zone="top-start" style={{ top: 0 }}>
          <UnreadBanner
            mark={`gallery-${theme}`}
            turns={3}
            firstNewAt={FIRST_NEW}
            onJump={() => {}}
            mode={mode}
            forceShown
            {...(count > 0 && { count })}
          />
        </div>
      )}
      <div style={{ height: part === "banner" ? 32 : 0 }} />
      <Reply text="I'll start by reading foo.rs to see how absent fields fail." />
      {/* The line's row takes no height; the turn gap under it is the transcript's, which it reads.
          Then the new turn's Worked for line, which look B lies on. The rows carry the transcript's
          row classes so the look's selectors (unread.css) read the same. The transcript places rows
          from the model (the line's row is 0 px, model.ts), so the row's own min-height and bottom
          padding (.acpmux-row) never move the next one; here they would, so they are off. */}
      <div
        className="acpmux-row acpmux-sinceDivider"
        style={
          {
            position: "relative",
            left: 0,
            right: 0,
            minHeight: 0,
            paddingBottom: 0,
            contain: "layout",
            // As in the transcript, the 0 px row takes no gap above it: its top is the row above's
            // end, so the gap it reads is the whole space between the two rows (#51747).
            // In the transcript the row is placed absolutely and keeps its 34 px box (.acpmux-row's
            // min-height), which its paint containment clips to, so the mark paints over the gap
            // under it. Here the box is that tall too, and the margin under it gives the height
            // back to the grid; `alignSelf: start` keeps the grid from stretching it.
            ...(task && { marginTop: -8, alignSelf: "start", height: 34, marginBottom: -34 }),
            // With a recap the row takes room and the transcript's turn gap above it, which the
            // words over the card's top end lie in (unread.css, B over a recap).
            ...(recap && !none && { marginTop: gap - 8 }),
            "--cv-since-gap": `${gap}px`,
          } as React.CSSProperties
        }
      >
        {!none && (
          <SinceDivider
            since={{
              key: `gallery-${theme}-${look ?? "default"}:41`,
              seq: 41,
              turns: 3,
              ...(recap && { recap: { key: `gallery-${theme}-${look}`, text: recapText, awayMs: 38 * 60_000 } }),
            }}
            onDismissRecap={() => {}}
            look={look}
            read={read}
            dwellMs={60 * 60_000}
            {...(count > 0 && { count })}
          />
        )}
      </div>
      <div
        className={`acpmux-row ${task ? "acpmux-system" : working ? "acpmux-working" : "acpmux-worked"}`}
        // The stage's grid gap is 8; the margin makes the gap under the line's row the transcript's.
        // Over a task line the line's row gave back the gap above it, so this row also gives back the
        // gap under it: the task line sits `gap` under the reply, as in the transcript.
        style={{
          position: "relative",
          left: 0,
          right: 0,
          marginTop: task ? gap - 16 : gap - 8,
          ...(task && { minHeight: 0 }),
        }}
      >
        {task ? <TaskLine /> : <Worked tokens={tokens} />}
      </div>
      <Reply text="Missing fields now default instead of failing; I added a test for each one." />
      <Reply text="The fuzz corpus ran clean for 10 minutes. The PR is ready for review." />
    </div>
  );
}

export default componentEntry<Props>({
  id: "agent-pane.since-divider",
  title: "Unread marker: the New line and the unread banner",
  area: "Agent pane",
  pane: true,
  height: 340,
  widths: { narrow: 420, normal: 640, wide: 820 },
  covers: ["agent-session/acpmux/conversation/SinceDivider.tsx"],
  styles: () => Promise.all([import("../styles.css"), import("./conversation.css"), import("./unread.css")]),
  load: async () => UnreadLooks,
  variants: {
    "line-worked": {
      note: 'B (shipped): folded into the next turn\'s Worked for line: "157 new messages" at its end and its rule lit in the accent; no height, it fades back to the plain rule.',
      props: { part: "line", theme: "dark", look: "worked" },
    },
    "line-steps": {
      note: "B between two flush one-line rows (Leo's shot): the line on their boundary and New on it, at its end, never on the next row.",
      props: { part: "line", theme: "dark", look: "worked", steps: true },
    },
    "line-ultra-narrow": {
      note: "B in a 200 px column: New shrinks toward the end of its line; it never wraps.",
      props: { part: "line", theme: "dark", look: "worked", column: 200 },
    },
    "line-ultra-narrow-faded": {
      note: "B in a 130 px column: New has faded; the lit divider alone marks the place.",
      props: { part: "line", theme: "dark", look: "worked", column: 130 },
    },
    "line-steps-narrow": {
      note: "B between flush one-line rows in a 200 px column: New shrunk, on the line.",
      props: { part: "line", theme: "dark", look: "worked", steps: true, column: 200 },
    },
    "line-worked-tokens": {
      note: 'B over the widest Worked for line (time and tokens): the tag keeps to its row at every width, "157 new messages" where there is room, "New" where it is tight, and at ultra tight "New" shrinks toward the line\'s end and fades (Leo, 2026-11-22: "at ultra tightness the new can shrink well and fade").',
      props: { part: "line", theme: "dark", look: "worked", tokens: true },
    },
    "line-worked-uncounted": {
      note: 'B before the rows are counted (or past the count\'s reach): "New" at its end, as before.',
      props: { part: "line", theme: "dark", look: "worked", count: 0 },
    },
    "line-thin": {
      note: 'A: a thin accent hairline across the middle of the turn gap, "157 new messages" muted at its center, as the terminal chat draws it; no height, it fades and narrows away toward the words.',
      props: { part: "line", theme: "dark", look: "line" },
    },
    "line-thin-few": {
      note: 'A after a short absence: "3 new messages". The count grows in place as rows arrive; only the words widen, never the row.',
      props: { part: "line", theme: "dark", look: "line", count: 3 },
    },
    "line-thin-one": {
      note: 'A with one message: "1 new message", the singular.',
      props: { part: "line", theme: "dark", look: "line", count: 1 },
    },
    "line-thin-capped": {
      note: 'A past the cap: "999+ new messages", so counting stays bounded however long the chat ran.',
      props: { part: "line", theme: "dark", look: "line", count: 4_210 },
    },
    "line-thin-uncounted": {
      note: "A before the rows are counted: the plain hairline, no words.",
      props: { part: "line", theme: "dark", look: "line", count: 0 },
    },
    "line-thin-light": {
      note: "A with its count in the light theme.",
      props: { part: "line", theme: "light", look: "line" },
    },
    "line-pill": {
      note: "C: a small New pill alone at the end of the turn gap, no rule; no height, it fades out.",
      props: { part: "line", theme: "dark", look: "pill" },
    },
    "no-line": {
      note: "No line: every look keeps the rows exactly here (the line takes no height).",
      props: { part: "line", theme: "dark", none: true },
    },
    "line-working": {
      note: "B over the running turn's Working for line: the same divider lit, New at its end.",
      props: { part: "line", theme: "dark", look: "worked", working: true },
    },
    "no-line-working": {
      note: "No line over the running turn's Working for line: where its divider sits.",
      props: { part: "line", theme: "dark", none: true, working: true },
    },
    "line-task": {
      note: "B over a Background task finished line (no Worked for divider): its own rule, centred in the gap, New on the rule's centre line.",
      props: { part: "line", theme: "dark", look: "worked", task: true },
    },
    "no-line-task": {
      note: "No line over a Background task finished line: where the rows sit.",
      props: { part: "line", theme: "dark", none: true, task: true },
    },
    "line-read": {
      note: "Read (dissipated after a moment on screen at a focused pane, or Mark read): nothing drawn, and nothing moved.",
      props: { part: "line", theme: "dark", look: "worked", read: true },
    },
    "line-recap": {
      note: 'Shipped, with the recap made for the same return (Leo, 2026-12-03: "the recap thing and what\'s new line conflict"): the card is the news, so its ring is lit in the accent while the line shows and "157 new messages" sits just above its top end, clear of the ×; it fades back to the plain card.',
      props: { part: "line", theme: "dark", look: "worked", recap: true },
    },
    "line-recap-points": {
      note: "Shipped, over a two-point recap as Leo's screenshot had, in the light theme.",
      props: { part: "line", theme: "light", look: "worked", recap: true, recapText: RECAP_POINTS },
    },
    "line-recap-before": {
      note: 'Before: the mark lay on the card\'s top edge with "157 new messages" hung inside its top end, printed over the × and the first point (the conflict).',
      props: { part: "line", theme: "dark", look: "worked", recap: true, recapText: RECAP_POINTS, recapAlt: "before" },
    },
    "line-recap-gap": {
      note: "Alternative: the whole mark on its own line, centred in the gap above the card; the card stays plain. Clear, but two separate things where one would do.",
      props: { part: "line", theme: "dark", look: "worked", recap: true, recapText: RECAP_POINTS, recapAlt: "gap" },
    },
    "line-recap-edge": {
      note: "Alternative: the accent rule on the card's top edge, the words above its end. Clear of the ×, but the straight rule runs past the card's rounded corners.",
      props: { part: "line", theme: "dark", look: "worked", recap: true, recapText: RECAP_POINTS, recapAlt: "edge" },
    },
    "line-recap-hidden": {
      note: "Alternative: the recap wins, no mark over it. Nothing collides, but a count of new messages under the card is lost.",
      props: { part: "line", theme: "dark", look: "worked", recap: true, recapText: RECAP_POINTS, recapAlt: "hidden" },
    },
    "line-light": {
      note: "Shipped look in the light theme: the theme's accent.",
      props: { part: "line", theme: "light", look: "worked" },
    },
    "line-image": {
      note: "Shipped look over a background image: the same tokens over the pane's glass.",
      props: { part: "line", theme: "image", look: "worked" },
    },
    "banner-expanded": {
      note: "Chosen: the glass bar at the top start, the line's count: 157 new messages since 3:42 PM | Mark read | collapse chevron.",
      props: { part: "banner", theme: "dark", mode: "expanded" },
    },
    "banner-collapsed": {
      note: "Collapsed: a small pill with the arrow and the count; the chevron expands it again.",
      props: { part: "banner", theme: "dark", mode: "collapsed" },
    },
    "banner-turns": {
      note: "Before the line's rows are counted: the turns acpmux counted, 3 new turns since 3:42 PM.",
      props: { part: "banner", theme: "dark", mode: "expanded", count: 0 },
    },
    "banner-light": {
      note: "Expanded in the light theme.",
      props: { part: "banner", theme: "light", mode: "expanded" },
    },
    "banner-image": {
      note: "Expanded over a background image: the glass keeps the words legible.",
      props: { part: "banner", theme: "image", mode: "expanded" },
    },
    "banner-collapsed-light": {
      note: "Collapsed in the light theme.",
      props: { part: "banner", theme: "light", mode: "collapsed" },
    },
  },
});
