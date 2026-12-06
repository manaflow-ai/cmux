// An agent's `## [▶ Open dev build](<the opener's link>)` line as Home's glass card (MessagesLabHome
// HomeActionCardRowProvider, manaflow-ai/cmux#75670): a glyph tile, the title, the tag and state, and a glass
// button whose fill is the download's progress. The app pushes the state (devBuilds.ts); the words in it are the
// app's own, so the card says what Home's says. The whole card is the link: its click goes where any link's does,
// and the app opens the build through the dev build opener (CmuxAppLinks), never a browser tab. Shift-Command
// still opens the link in the other browser.
import { useEffect } from "react";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import type { DevBuildLink } from "./devBuildCardModel";
import { useDevBuild, watchDevBuild } from "./devBuilds";
import "./devBuildCard.css";

/** While the card is on the page, the app watches its build. */
function useWatchedDevBuild(tag: string) {
  // oxlint-disable-next-line react-hooks/exhaustive-deps -- the watch follows the tag only.
  useEffect(() => watchDevBuild(tag), [tag]);
  return useDevBuild(tag);
}

export function DevBuildCard({ link }: { link: DevBuildLink }) {
  const t = useT();
  // A click changes nothing here: the opener's stream reports it (Opening…, the percent), pushed by the app.
  const state = useWatchedDevBuild(link.tag);
  const title = link.pullRequest ? t("devBuild.titlePR", { n: link.pullRequest }) : t("devBuild.title");
  const percent = state?.progress === undefined ? undefined : Math.round(state.progress * 100);
  const failed = state?.dot === "failed";
  const className = `cv-devbuild${state?.busy ? " is-busy" : ""}${failed ? " is-failed" : ""}`;
  return (
    <a
      className={className}
      href={link.url}
      target="_blank"
      rel="noreferrer"
    >
      <span className="cv-devbuild__body ui-glass" data-glass-level="chip">
        <span className="cv-devbuild__tile" aria-hidden="true">
          <Icon name={failed ? "status.warning" : "package"} size={15} />
        </span>
        <span className="cv-devbuild__text">
          <span className="cv-devbuild__title">{title}</span>
          <span className="cv-devbuild__detail">
            {state?.dot && <span className={`cv-devbuild__dot is-${state.dot}`} aria-hidden="true" />}
            <span className="cv-devbuild__status">{state?.status ?? link.tag}</span>
          </span>
        </span>
        <span className="cv-devbuild__button">
          {percent !== undefined && <span className="cv-devbuild__fill" style={{ width: `${percent}%` }} />}
          <span className="cv-devbuild__word">{state?.button ?? t("devBuild.open")}</span>
        </span>
      </span>
    </a>
  );
}
