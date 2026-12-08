import type { ComponentType } from "react";
import {
  AppWindow,
  Columns2,
  Contrast,
  Copy,
  Globe,
  Layers,
  MessagesSquare,
  Moon,
  Paintbrush,
  Search,
  SquarePlus,
  Sun,
} from "./icons";
import type { State } from "./model";

type Glyph = ComponentType<{ size?: number; strokeWidth?: number; className?: string }>;

/** One palette row: an action of feat-cmux-next's catalog (plans/cmux-next/action-catalog.json), its title,
 * glyph (the SF Symbol's closest Lucide glyph) and default keys. */
type Command = { id: string; title: string; icon: Glyph; keys?: string[] };

/** The empty palette: Suggested, then the command folders, as cmux NEXT opens it. */
const SUGGESTED: Command[] = [
  { id: "newTab", title: "New Tab", icon: SquarePlus, keys: ["⌘", "T"] },
  { id: "splitRight", title: "Split Right", icon: Columns2, keys: ["⌘", "D"] },
  { id: "newBrowserTab", title: "New Browser Tab", icon: Globe, keys: ["⇧", "⌘", "L"] },
  { id: "newAgentChat", title: "New Agent Chat", icon: MessagesSquare, keys: ["⌘", "I"] },
  { id: "newWorkspace", title: "New Workspace", icon: SquarePlus, keys: ["⌘", "N"] },
];
const FOLDERS: Command[] = [
  { id: "folder.window", title: "Window", icon: AppWindow },
  { id: "folder.workspace", title: "Workspace", icon: Layers },
  { id: "folder.tabs", title: "Tabs", icon: Copy },
  { id: "folder.browser", title: "Browser and Viewers", icon: Globe },
];
/** What a typed query searches here: the commands above and the Appearance ones. */
const COMMANDS: Command[] = [
  { id: "appearance.mode.system", title: "Appearance: Match System", icon: Contrast },
  { id: "appearance.mode.light", title: "Appearance: Light", icon: Sun },
  { id: "appearance.mode.dark", title: "Appearance: Dark", icon: Moon },
  { id: "appearance.customize", title: "Customize Appearance…", icon: Paintbrush },
  ...SUGGESTED,
];

/** The empty root's scope hints (PaletteModel.prefixHintItems): each prefix and its short title. */
const HINTS = [
  ["@", "Tabs"],
  ["#", "Workspaces"],
  [">", "Commands"],
  [",", "Settings"],
  ["?", "Scopes"],
] as const;

type Section = { title: string; rows: Command[] };

/** The palette's sections for `query`: Suggested and the folders when empty, else the commands whose title
 * holds it (a title starting with it first). */
export function paletteResults(query: string): Section[] {
  const q = query.trim().toLowerCase();
  if (!q) {
    return [
      { title: "Suggested", rows: SUGGESTED },
      { title: "Commands", rows: FOLDERS },
    ];
  }
  const hits = COMMANDS.filter((c) => c.title.toLowerCase().includes(q));
  hits.sort((a, b) => Number(!a.title.toLowerCase().startsWith(q)) - Number(!b.title.toLowerCase().startsWith(q)));
  return [{ title: "Commands", rows: hits }];
}

/** The result rows of `query` in list order. */
export function paletteRows(query: string): Command[] {
  return paletteResults(query).flatMap((s) => s.rows);
}

/** A row title with the typed text in the semibold match face (PaletteRowCell). */
function Title({ text, query }: { text: string; query: string }) {
  const q = query.trim().toLowerCase();
  const at = q ? text.toLowerCase().indexOf(q) : -1;
  if (at < 0) return <span className="cp-title">{text}</span>;
  return (
    <span className="cp-title matched">
      {text.slice(0, at)}
      <b>{text.slice(at, at + q.length)}</b>
      {text.slice(at + q.length)}
    </span>
  );
}

function Keys({ keys }: { keys: string[] }) {
  return (
    <span className="cp-keys">
      {keys.map((k) => (
        <span key={k} className="cp-key">
          {k}
        </span>
      ))}
    </span>
  );
}

/**
 * cmux NEXT's command palette (⌘⇧P), drawn to feat-cmux-next's PaletteLayout spec: a 750 x 475 pt card with
 * 26 pt corners, 18% down the window, a 58 pt field, 38 pt rows with 22 pt icon tiles, and the foot's hint
 * capsule; colors are the theme's palette tokens (ThemeTokens for GitHub Dark Default).
 */
export function CommandPalette({ s }: { s: State }) {
  const p = s.palette;
  const sections = paletteResults(p?.query ?? "");
  const listContentHeight =
    16 +
    sections.reduce(
      (sum, section, si) => sum + (si === 0 ? 25 : 33) + section.rows.length * 38,
      0,
    );
  const overflowsBottom = listContentHeight > 367;
  let index = 0;
  return (
    <div className={`cp${p ? " open" : ""}`} aria-hidden="true">
      <div className="cp-field">
        <Search className="cp-mag" size={20} strokeWidth={1.8} />
        <span className={`cp-input${p?.query ? "" : " ph"}`}>
          {p && !p.query && <span className="caret empty" />}
          {p?.query || "Search for commands…"}
          {p && p.query && <span className="caret" />}
        </span>
      </div>
      <div className={`cp-list${overflowsBottom ? " fade-bottom" : ""}`}>
        {sections.map((section, si) => (
          <div key={section.title} className={`cp-section${si === 0 ? " first" : ""}`}>
            <div className="cp-header">{section.title}</div>
            {section.rows.map((row) => {
              const Icon = row.icon;
              const on = p?.sel === index++;
              return (
                <div key={row.id} className={`cp-row${on ? " on" : ""}`}>
                  <span className="cp-tile">
                    <Icon size={14} strokeWidth={1.8} />
                  </span>
                  <Title text={row.title} query={p?.query ?? ""} />
                  {row.keys ? <Keys keys={row.keys} /> : row.id.startsWith("folder.") ? null : <span className="cp-kind">Command</span>}
                </div>
              );
            })}
          </div>
        ))}
      </div>
      <div className="cp-foot">
        {!p?.query ? (
          <span className="cp-hints">
            {HINTS.map(([prefix, title]) => (
              <span key={prefix}>
                <i>{prefix}</i>
                {title}
              </span>
            ))}
          </span>
        ) : (
          <span className="cp-page">
            <span className="cp-page-ic">⌘</span>
            Commands
          </span>
        )}
        <span className="cp-pill">
          <span className="cp-button primary">
            Run Command <Keys keys={["↩"]} />
          </span>
          <span className="cp-button">
            Actions <Keys keys={["⌘", "K"]} />
          </span>
        </span>
      </div>
    </div>
  );
}

/** The keys just pressed, as key caps under the window's middle (a screencast's key overlay). */
export function KeyHud({ keys }: { keys: string[] | null }) {
  return (
    <div className={`key-hud${keys ? " on" : ""}`} aria-hidden="true">
      {(keys ?? []).map((k, i) => (
        <span key={`${k}-${i}`} className="key-cap">
          {k}
        </span>
      ))}
    </div>
  );
}
