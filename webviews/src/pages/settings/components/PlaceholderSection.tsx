import { Button } from "../../../ui/Button";
import { useSettingsSelector, useStore } from "../context";
import { settingsFileName } from "../format";
import { t } from "../strings";
import { ActionRow } from "./ActionRow";

/** Developer's file action: open the settings file directly. */
export function PlaceholderSection({ section }: { section: string }) {
  const store = useStore();
  const host = useSettingsSelector((s) => s.host);
  const fileName = settingsFileName(host);
  return (
    <section className="group">
      <div className="rows">
        {section === "advanced" && (
          <ActionRow title={t("settingsPage.openConfig", fileName)} help={t("settingsPage.openConfigHelp")}>
            <Button type="button" className="button" onClick={() => store.openNative("cmuxJSON")}>
              {t("settingsPage.openConfig", fileName)}
            </Button>
          </ActionRow>
        )}
      </div>
    </section>
  );
}
