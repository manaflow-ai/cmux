import { ArrowLeft, ArrowRight, ChevronDown, CircleAlert, Pin, Plus } from "./icons";
import { SPACES, type State } from "./model";

/** SF Symbols "sidebar.left", drawn to the capture's 15x12 box. */
function SidebarGlyph() {
  return (
    <svg
      className="tb-icon"
      style={{ left: 95, top: 15, color: "#787c82" }}
      width="15"
      height="12"
      viewBox="0 0 15 12"
      fill="none"
    >
      <rect
        x="0.7"
        y="0.7"
        width="13.6"
        height="10.6"
        rx="2.6"
        stroke="currentColor"
        strokeWidth="1.2"
      />
      <path d="M5.5 1v10" stroke="currentColor" strokeWidth="1.2" />
    </svg>
  );
}

/** SF Symbols "house", 13x12. */
function HouseGlyph() {
  return (
    <svg className="chief-icon" width="13" height="12" viewBox="0 0 13 12" fill="none">
      <path
        d="M1.2 5.4L6.5 1l5.3 4.4V10a1 1 0 0 1-1 1H8.2V7.6H4.8V11H2.2a1 1 0 0 1-1-1V5.4z"
        stroke="currentColor"
        strokeWidth="1.2"
        strokeLinejoin="round"
      />
    </svg>
  );
}

/** SF Symbols "magnifyingglass", drawn to the footer capture's 14x13 box. */
function SearchGlyph({ left }: { left: number }) {
  return (
    <svg
      className="sb-search"
      style={{ left }}
      width="14"
      height="13"
      viewBox="0 0 14 13"
      fill="none"
    >
      <circle cx="5.7" cy="5.7" r="4.8" stroke="currentColor" strokeWidth="1.35" />
      <path d="M9.3 9.3 12.6 12.2" stroke="currentColor" strokeWidth="1.35" strokeLinecap="round" />
    </svg>
  );
}

const GROUPS = {
  launch: { pill: "#78411a", bar: "#d48758", text: "#fbe8dc" },
  product: { pill: "#58447d", bar: "#a891d4", text: "#f3e8ff" },
} as const;

/** The left column: traffic lights and toolbar, Chief, the shown space's workspaces, the footer and its spaces strip. */
export function Sidebar({ s, width }: { s: State; width: number }) {
  let i = 0;
  const delay = () => ({ animationDelay: `${180 + 40 * i++}ms` });
  return (
    <aside className={`sidebar${s.listRows ? " list" : ""}`} style={{ width }}>
      <div className="titlebar">
        <div className={`lights${s.focused ? " on" : ""}`}>
          <span />
          <span />
          <span />
        </div>
        <SidebarGlyph />
        <ArrowLeft className="tb-icon" style={{ left: 126, top: 12 }} size={18} strokeWidth={1.65} />
        <ArrowRight className="tb-icon dim" style={{ left: 157, top: 12 }} size={18} strokeWidth={1.65} />
        <Plus className="tb-icon" style={{ left: width - 28.5, top: 12 }} size={18} strokeWidth={1.55} />
      </div>
      <div className="rows">
        <div className="row chief row-in" style={delay()}>
          <HouseGlyph />
          <span className="chief-label">Chief</span>
        </div>
        {s.listRows?.map((r, i) => (
          <div key={r.name} className="row list-row row-in" style={delay()}>
            <span className={`sel${s.listSel === i ? " on" : ""}`} />
            {r.pin && <Pin className="pin-ic" size={13} strokeWidth={2} />}
            <span className="list-label">{r.name}</span>
            {r.busy && <span className="row-busy" />}
            {r.alert && <CircleAlert className="row-alert" size={14} strokeWidth={2} />}
            {r.dot && <span className="row-dot" />}
          </div>
        ))}
        {!s.listRows && (
          // The spaces are pages side by side; a switch slides them (SidebarSpacePaging). Chief stays still.
          <div className="space-pages">
            <div className="space-track" style={{ transform: `translateX(${-100 * s.space}%)` }}>
              {SPACES.map((space) => (
                <div key={space.id} className="space-page">
                  {space.rows.map((r) => {
                    if (r.header) {
                      const g = GROUPS[r.id as keyof typeof GROUPS];
                      const groupRing = space.rows.some(
                        (row) => !row.header && row.group === r.id && s.workspaces[row.id]?.ring,
                      );
                      return (
                        <div
                          key={r.id}
                          className="group-pill row-in"
                          style={{ background: g.pill, color: g.text, ...delay() }}
                        >
                          <span>{r.header}</span>
                          {groupRing ? (
                            <span className="group-ring-dot" />
                          ) : (
                            <ChevronDown className="group-chev" size={18} strokeWidth={2.2} />
                          )}
                        </div>
                      );
                    }
                    const w = s.workspaces[r.id];
                    const g = r.group ? GROUPS[r.group] : null;
                    const sel = s.ws === r.id;
                    return (
                      <div key={r.id} className="row ws-row row-in" data-t={`ws-${r.id}`} style={delay()}>
                        {g && <span className="group-bar" style={{ background: g.bar }} />}
                        <span className={`sel${sel ? " on" : ""}`} />
                        <span className="ws-label">{w.name}</span>
                        {w.ring && <span className="ring-dot" />}
                      </div>
                    );
                  })}
                </div>
              ))}
            </div>
          </div>
        )}
      </div>
      <div className="sb-footer">
        <span className="avatar" data-t="avatar">
          D
        </span>
        {/* The spaces strip: a dot per space, the chip on the shown one, then "+" (ProfileBarView). */}
        <span className="space-chip" style={{ transform: `translateX(${28 * s.space}px)` }} />
        {SPACES.map((space, p) => (
          <span
            key={space.id}
            className="space-dot"
            data-t={`space-${space.id}`}
            style={{ left: 95 + 28 * p, background: space.color }}
          />
        ))}
        <Plus className="space-plus" size={18} strokeWidth={1.65} />
        <SearchGlyph left={width - 25} />
      </div>
    </aside>
  );
}
