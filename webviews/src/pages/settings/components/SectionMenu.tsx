import { memo, Fragment } from "react";
import { Menu, MenuButton, MenuGroup, MenuPopup, MenuRadioGroup, MenuRadioItem } from "../../../ui/Menu";
import { useSettingsState } from "../context";
import { shownSidebarSections, type Category } from "../categories";
import { Icon } from "../icons";
import { t, text } from "../strings";

/** The narrow pane's layout, where this button stands for the sidebar list (layout.css). */
export const NARROW_SETTINGS = "(max-width: 600px)";

/** Category-specific icon overrides, as the sidebar draws them (SectionList.tsx). */
const ICON_OVERRIDES: Readonly<Record<string, string>> = { developer: "key" };

function CategoryLabel({ category }: { category: Category }) {
  return (
    <span className="section-menu-label">
      <span className="section-icon" data-category={category.id} aria-hidden="true">
        <Icon name={ICON_OVERRIDES[category.id] ?? category.symbol} />
      </span>
      <span className="section-name">{text(category.title)}</span>
    </span>
  );
}

/**
 * The categories of a narrow Settings pane (layout.css, max-width 600px): one pop-up button that
 * names the shown category, whose menu lists every category under its section's header. It replaced
 * a horizontal tab strip that scrolled sideways and cut categories off at both edges ("ditor",
 * "Computer U"; https://github.com/manaflow-ai/cmux/issues/74453). A wide pane keeps the sidebar
 * (SectionList) and hides this button.
 */
export const SectionMenu = memo(function SectionMenu({
  current,
  onPick,
}: {
  current: string | null;
  onPick: (section: string) => void;
}) {
  const state = useSettingsState();
  const sections = shownSidebarSections(state.host?.dev_build === true);
  const shown = sections.flatMap(({ categories }) => categories).find((category) => category.id === current);
  return (
    <div className="ui-select select section-menu">
      <Menu>
        <MenuButton
          className="ui-select-button section-menu-button"
          label={t("settingsPage.sections")}
          data-menu="settings-sections"
          aria-haspopup="menu"
          fieldTrigger
        >
          <span className="ui-select-value">
            {shown ? <CategoryLabel category={shown} /> : t("settingsPage.sections")}
          </span>
          <span className="ui-select-chevron" aria-hidden="true" />
        </MenuButton>
        <MenuPopup className="ui-select-popup section-menu-popup" label={t("settingsPage.sections")} matchTrigger>
          <MenuRadioGroup value={current ?? ""} onValueChange={onPick}>
            {sections.map(({ section, categories }) => {
              const items = categories.map((category) => (
                <MenuRadioItem
                  key={category.id}
                  value={category.id}
                  closeOnClick
                  className="ui-select-option section-menu-item"
                >
                  <CategoryLabel category={category} />
                </MenuRadioItem>
              ));
              return section.title ? (
                <MenuGroup key={section.id} label={text(section.title)}>
                  {items}
                </MenuGroup>
              ) : (
                <Fragment key={section.id}>{items}</Fragment>
              );
            })}
          </MenuRadioGroup>
        </MenuPopup>
      </Menu>
    </div>
  );
});
