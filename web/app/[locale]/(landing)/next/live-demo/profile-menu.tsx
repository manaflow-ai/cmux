import {
  AppWindow,
  Check,
  ChevronRight,
  CircleHelp,
  CircleUserRound,
  Cloud,
  Contrast,
  MessageSquareWarning,
  Moon,
  Plus,
  Settings,
  Sun,
} from "./icons";
import type { State } from "./model";

type LucideIcon = typeof Plus;

/**
 * The sidebar profile menu as cmux NEXT builds it, signed out (feat-cmux-next
 * CmuxNextActions/ProfileMenuSpec.swift and ProfileMenuBuilder.make): the creation rows with their
 * shortcuts, then Settings…, Cloud, Appearance ›, Send Feedback and Help ›, then Sign In. Titles and
 * shortcuts are the action catalog's (cmux-action-catalog); each SF Symbol is drawn by its closest
 * Lucide glyph. The app pops it up as a native NSMenu; the geometry below is measured off a nightly
 * capture of that menu (28 pt rows, 5 pt insets, 9 pt separators).
 */
type Row = { id: string; title: string; icon: LucideIcon; key?: string; sub?: boolean };
const SECTIONS: Row[][] = [
  [
    { id: "new-workspace", title: "New Workspace", icon: Plus, key: "⌘N" },
    { id: "new-window", title: "New Window", icon: AppWindow, key: "⇧⌘N" },
  ],
  [
    { id: "settings", title: "Settings…", icon: Settings, key: "⌘," },
    { id: "cloud", title: "Cloud", icon: Cloud },
    { id: "appearance", title: "Appearance", icon: Contrast, sub: true },
    { id: "feedback", title: "Send Feedback", icon: MessageSquareWarning },
    { id: "help", title: "Help", icon: CircleHelp, sub: true },
  ],
  [{ id: "sign-in", title: "Sign In", icon: CircleUserRound }],
];

const MODES: { id: State["appearance"]; title: string; icon: LucideIcon }[] = [
  { id: "system", title: "Match System", icon: Contrast },
  { id: "light", title: "Light", icon: Sun },
  { id: "dark", title: "Dark", icon: Moon },
];

function MenuRow({ row, hover, checked }: { row: Row; hover: boolean; checked?: boolean }) {
  const Icon = row.icon;
  return (
    <div className={`pm-row${hover ? " hover" : ""}`} data-t={`pm-${row.id}`}>
      {checked !== undefined && <span className="pm-state">{checked && <Check size={12} strokeWidth={2.6} />}</span>}
      <Icon className="pm-ic" size={13} strokeWidth={1.9} />
      <span className="pm-title">{row.title}</span>
      {row.key && <span className="pm-key">{row.key}</span>}
      {row.sub && <ChevronRight className="pm-chev" size={13} strokeWidth={2} />}
    </div>
  );
}

export function ProfileMenu({ s }: { s: State }) {
  return (
    <>
      <div className={`pm${s.menu ? " open" : ""}`}>
        {SECTIONS.map((rows, i) => (
          <div key={i} className="pm-section">
            {i > 0 && <div className="pm-sep" />}
            {rows.map((r) => (
              <MenuRow key={r.id} row={r} hover={s.menuHover === r.id || (r.id === "appearance" && s.submenu)} />
            ))}
          </div>
        ))}
      </div>
      <div className={`pm pm-sub${s.menu && s.submenu ? " open" : ""}`}>
        {MODES.map((m) => (
          <MenuRow
            key={m.id}
            row={{ id: `mode-${m.id}`, title: m.title, icon: m.icon }}
            hover={s.menuHover === `mode-${m.id}`}
            checked={s.appearance === m.id}
          />
        ))}
      </div>
    </>
  );
}
