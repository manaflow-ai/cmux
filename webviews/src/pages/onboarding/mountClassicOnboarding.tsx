import { createRoot } from "react-dom/client";
import { UiProvider, languageDirection } from "../../ui/UiProvider";
import type { StringTable } from "../shared/i18n";
import { renderLocalized } from "../shared/localizedRoot";
import type { PageClient } from "../shared/pageClient";
import { OnboardingPage } from "./Onboarding";
import { OnboardingStore } from "./store";

export function mountClassicOnboarding(root: HTMLElement, client: PageClient | null, table: StringTable): void {
  const store = new OnboardingStore(client);
  renderLocalized(createRoot(root), table, (strings) => (
    <UiProvider container={root} dir={languageDirection(strings.language)}>
      <OnboardingPage store={store} strings={strings} />
    </UiProvider>
  ));
  void store.start();
}
