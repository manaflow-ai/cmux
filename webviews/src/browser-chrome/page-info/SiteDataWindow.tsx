// Page Info's On-device site data window: every site that stored cookies or other data while the
// page was open, each with a delete button, and Done. The web twin of the native SiteDataWindow; the
// host (PageInfoWindows) deletes and pushes the new list.
import type { FormEvent } from "react";
import { SubsetIcon } from "../../agent-session/acpmux/icons/SubsetIcon";
import { SITE_DATA_ICONS } from "./siteDataIcons";
import type { Strings } from "../../pages/shared/i18n";
import { Button } from "../../ui/Button";
import { DialogButton } from "../../ui/DialogButton";
import { WindowFrame, WindowRow } from "./PageInfoWindowParts";
import { pageInfoStrings } from "./strings";
import type { PageInfoWindowCommand, SiteDataEntry, SiteDataState } from "./windows";

/**
 * - `parity`: today's native list (each site says whether it is this site or a third party).
 * - `grouped`: this site and third parties under their own headings.
 * - `compact`: one line per site, its details trailing.
 */
export type SiteDataLook = "parity" | "grouped" | "compact";

export type SiteDataWindowProps = {
  state: SiteDataState;
  onCommand: (command: PageInfoWindowCommand) => void;
  look?: SiteDataLook;
  strings?: Strings;
};

/** A site's details: this site or third party (unless a heading says it), cookies, other data. */
export function siteDataDetails(strings: Strings, entry: SiteDataEntry, withParty: boolean): string {
  const details: string[] = [];
  if (withParty)
    details.push(strings.t(entry.isThirdParty ? "pageInfo.siteData.thirdParty" : "pageInfo.siteData.thisSite"));
  if (entry.cookieCount > 0) details.push(strings.format("pageInfo.siteData.cookies", String(entry.cookieCount)));
  if (entry.hasOtherData) details.push(strings.t("pageInfo.siteData.otherData"));
  return details.join(" · ");
}

function Entries({
  entries,
  withParty,
  strings,
  send,
}: {
  entries: SiteDataEntry[];
  withParty: boolean;
  strings: Strings;
  send: (command: PageInfoWindowCommand) => void;
}) {
  return (
    <ul className="piw-list">
      {entries.map((entry) => {
        const label = strings.format("pageInfo.siteData.deleteFor", entry.domain);
        return (
          <WindowRow
            key={entry.domain}
            id={`pageInfo.siteData.${entry.domain}`}
            icon={<SubsetIcon catalog={SITE_DATA_ICONS} name="link.web" size={16} row />}
            title={entry.domain}
            subtitle={siteDataDetails(strings, entry, withParty) || undefined}
            trailing={
              <Button
                icon
                size="sm"
                variant="ghost"
                aria-label={label}
                title={label}
                onClick={() => send({ type: "deleteSiteData", domain: entry.domain })}
              >
                <SubsetIcon catalog={SITE_DATA_ICONS} name="action.delete" size={14} row />
              </Button>
            }
          />
        );
      })}
    </ul>
  );
}

export function SiteDataWindow({
  state,
  onCommand,
  look = "parity",
  strings = pageInfoStrings(),
}: SiteDataWindowProps) {
  const t = strings.t;
  const close = () => onCommand({ type: "close" });
  const done = (event: FormEvent) => {
    event.preventDefault();
    close();
  };
  const entries = state.entries;
  let firstParty: SiteDataEntry[] | undefined;
  let thirdParty: SiteDataEntry[] | undefined;
  if (look === "grouped" && entries && entries.length > 0) {
    firstParty = [];
    thirdParty = [];
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      if (entry.isThirdParty) thirdParty.push(entry);
      else firstParty.push(entry);
    }
  }
  return (
    <WindowFrame look={look} label={t("pageInfo.siteData.subtitle")} onClose={close} onReturn={close}>
      <form className="piw-section" onSubmit={done}>
        {!entries && <p className="piw-muted">{t("pageInfo.loading")}</p>}
        {entries?.length === 0 && <p className="piw-muted">{t("pageInfo.siteData.empty")}</p>}
        {entries && entries.length > 0 && look !== "grouped" && (
          <Entries entries={entries} withParty strings={strings} send={onCommand} />
        )}
        {firstParty && firstParty.length > 0 && (
          <div key="thisSite" className="piw-list">
            <h2 className="piw-title">{t("pageInfo.siteData.thisSite")}</h2>
            <Entries entries={firstParty} withParty={false} strings={strings} send={onCommand} />
          </div>
        )}
        {thirdParty && thirdParty.length > 0 && (
          <div key="thirdParty" className="piw-list">
            <h2 className="piw-title">{t("pageInfo.siteData.thirdParty")}</h2>
            <Entries entries={thirdParty} withParty={false} strings={strings} send={onCommand} />
          </div>
        )}
        <div className="piw-footer">
          <DialogButton
            dialogKey="return"
            type="submit"
            className="ui-button ui-btn"
            data-variant="solid"
            data-size="md"
          >
            {t("pageInfo.done")}
          </DialogButton>
        </div>
      </form>
    </WindowFrame>
  );
}
