// l10n-allow-file: gallery-only design study, not shipped UI.
// Where a provider account signs in and out next to the composer (Leo 2026-12-10: "people being
// able to sing in and out of whatever respetive accounts on the new tab page/wherever the composer
// may be and not just the settings"). Each design draws the real classes of the picker's accounts
// panel (quickModelColumns.css) and the composer's unsigned strip (UnsignedTopStrip.tsx), with
// sample rows; the shipped one is `row-action`.
import React from "react";

export type InlineAccountDesign = "row-action" | "trailing-menu" | "composer-chip" | "footer-manage";

type Row = { name: string; sub: string; current?: boolean };
const ROWS: Row[] = [
  { name: "Personal", sub: "Claude Max", current: true },
  { name: "Work", sub: "Claude Team" },
];

function Tile({ name }: { name: string }) {
  return (
    <span className="acpmux-cols-acct-tile" aria-hidden="true" data-design-tile="">
      {name.slice(0, 1)}
    </span>
  );
}

function AccountRow({ row, trail, hover }: { row: Row; trail?: React.ReactNode; hover?: boolean }) {
  return (
    <div
      className="acpmux-cols-row acpmux-cols-acct-row"
      data-selected={row.current ? "" : undefined}
      data-design-hover={hover ? "" : undefined}
    >
      <Tile name={row.name} />
      <span className="acpmux-cols-acct-main">
        <span className="acpmux-cols-name">{row.name}</span>
        <span className="acpmux-cols-acct-sub">{row.sub}</span>
      </span>
      <span className="acpmux-cols-acct-trail">
        {trail}
        <span className="acpmux-cols-check">{row.current ? "✓" : null}</span>
      </span>
    </div>
  );
}

function Panel({ children, foot }: { children: React.ReactNode; foot?: React.ReactNode }) {
  return (
    <div className="acpmux-cols-accounts inline-acct-design-panel">
      <header className="acpmux-cols-subhead">
        <span className="acpmux-cols-subhead-center">
          <span className="acpmux-cols-subhead-label">
            <span className="acpmux-cols-subhead-title">Claude</span> accounts
          </span>
        </span>
      </header>
      <div className="acpmux-cols-accounts-body">{children}</div>
      <hr className="acpmux-cols-sep" />
      <div className="acpmux-cols-subfoot">
        {foot ?? (
          <div className="acpmux-cols-add">
            <span className="acpmux-cols-name acpmux-cols-add-label">+ Add Claude account</span>
            <span className="acpmux-cols-add-hint">Browser, token, or key</span>
          </div>
        )}
      </div>
    </div>
  );
}

function Strip({ lead, detail, action }: { lead: string; detail: string; action: string }) {
  return (
    <div className="acpmux-composer-remote-note acpmux-unsigned-top-strip" role="note">
      <div className="acpmux-unsigned-top-strip-left">
        <strong>{lead}</strong> <span>{detail}</span>
      </div>
      <button type="button" className="acpmux-cols-signin">
        {action}
      </button>
    </div>
  );
}

function Composer({ chip }: { chip?: React.ReactNode }) {
  return (
    <div className="inline-acct-design-composer">
      <div className="inline-acct-design-input">Ask anything</div>
      <div className="inline-acct-design-bar">
        <span className="inline-acct-design-model">Opus 5.5</span>
        {chip}
      </div>
    </div>
  );
}

export function InlineAccountDesigns({ design }: { design: InlineAccountDesign }) {
  if (design === "row-action")
    return (
      <div className="inline-acct-design">
        <Strip lead="No Claude account connected." detail="Add an account to send messages." action="Add account" />
        <Panel>
          {ROWS.map((row, index) => (
            <AccountRow
              key={row.name}
              row={row}
              hover={index === 1}
              trail={
                <button type="button" className="acpmux-cols-acct-signout" data-design-shown="">
                  Sign out
                </button>
              }
            />
          ))}
        </Panel>
      </div>
    );
  if (design === "trailing-menu")
    return (
      <div className="inline-acct-design">
        <Panel>
          {ROWS.map((row, index) => (
            <AccountRow
              key={row.name}
              row={row}
              trail={<span className="inline-acct-design-more">{index === 1 ? "⋯" : ""}</span>}
            />
          ))}
          <div className="inline-acct-design-popover" role="menu">
            <div role="menuitem">Use for new chats</div>
            <div role="menuitem">Sign out</div>
            <div role="menuitem">Remove</div>
          </div>
        </Panel>
      </div>
    );
  if (design === "composer-chip")
    return (
      <div className="inline-acct-design">
        <Composer
          chip={
            <span className="inline-acct-design-chip">
              <Tile name="P" /> Personal ▾
            </span>
          }
        />
        <div className="inline-acct-design-popover" role="menu">
          <div role="menuitem">✓ Personal</div>
          <div role="menuitem">Work</div>
          <hr className="acpmux-cols-sep" />
          <div role="menuitem">Add Claude account…</div>
          <div role="menuitem">Sign out of Personal</div>
        </div>
      </div>
    );
  return (
    <div className="inline-acct-design">
      <Panel
        foot={
          <div className="acpmux-cols-add">
            <span className="acpmux-cols-name acpmux-cols-add-label">+ Add account</span>
            <span className="acpmux-cols-add-hint">Manage…</span>
          </div>
        }
      >
        {ROWS.map((row) => (
          <AccountRow key={row.name} row={row} />
        ))}
      </Panel>
      <div className="inline-acct-design-sheet">
        <strong>Manage Claude accounts</strong>
        {ROWS.map((row) => (
          <div key={row.name} className="inline-acct-design-sheet-row">
            <span>{row.name}</span>
            <span>Use · Sign out · Remove</span>
          </div>
        ))}
      </div>
    </div>
  );
}
