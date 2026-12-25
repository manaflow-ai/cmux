// Ensures hot Settings pickers, editors, and cards compile cleanly under React Compiler with
// zero bailouts and active _c(N) memoization slots.
import { readFileSync } from "node:fs";
import path from "node:path";
import { transformSync } from "@babel/core";
import { expect, test } from "bun:test";
import { REACT_COMPILER_TARGET } from "../../../reactCompiler.mjs";
import { compilerSkips } from "../../../scripts/reactCompilerSkips.mjs";

const SETTINGS_COMPILED_FILES = [
  "src/pages/settings/components/ThemePicker.tsx",
  "src/pages/settings/components/FontPicker.tsx",
  "src/pages/settings/editors/NumberEditor.tsx",
  "src/pages/settings/editors/Phase1Editors.tsx",
  "src/pages/settings/components/ThemeFiles.tsx",
  "src/pages/settings/components/AgentHooksSection.tsx",
  "src/pages/settings/components/AgentMcpServers.tsx",
  "src/pages/settings/components/AgentSkillsCard.tsx",
  "src/pages/settings/components/ArchivedWorkspacesCard.tsx",
  "src/pages/settings/components/ArtBrowser.tsx",
  "src/pages/settings/components/AutomationsCard.tsx",
  "src/pages/settings/components/BackdropScope.tsx",
  "src/pages/settings/components/BillingCard.tsx",
  "src/pages/settings/components/BillingInference.tsx",
  "src/pages/settings/components/ChatGPTDevicePanel.tsx",
  "src/pages/settings/components/ChiefContactSheet.tsx",
  "src/pages/settings/components/ChiefsCard.tsx",
  "src/pages/settings/components/CloudSectionCards.tsx",
  "src/pages/settings/components/ComputeCard.tsx",
  "src/pages/settings/components/DeveloperTokensCard.tsx",
  "src/pages/settings/components/EnvironmentVaultCard.tsx",
  "src/pages/settings/components/EnvironmentsSetup.tsx",
  "src/pages/settings/components/IncludedModelsSection.tsx",
  "src/pages/settings/components/IntegrationsHubCard.tsx",
  "src/pages/settings/components/McpServersCard.tsx",
  "src/pages/settings/components/ModelConnectionFields.tsx",
  "src/pages/settings/components/ModelEndpointForm.tsx",
  "src/pages/settings/components/ModelProviderPicker.tsx",
  "src/pages/settings/components/RemoteHostsExperiment.tsx",
  "src/pages/settings/components/SharedLinksCard.tsx",
  "src/pages/settings/components/WorktreeSetupCard.tsx",
  "src/pages/settings/components/useSettingsSignIn.ts",
];

const webviewsRoot = path.resolve(import.meta.dir, "../../..");

test("32 Settings components, pickers, and editors compile with zero React Compiler bailouts", () => {
  const bails: string[] = [];
  let totalSlots = 0;
  for (const rel of SETTINGS_COMPILED_FILES) {
    const abs = path.join(webviewsRoot, rel);
    const source = readFileSync(abs, "utf8");
    const events: Array<{
      kind: string;
      detail?: { reason?: string; loc?: { start?: { line?: number } } };
      fnLoc?: { start?: { line?: number } };
      data?: string;
    }> = [];
    const result = transformSync(source, {
      filename: abs,
      babelrc: false,
      configFile: false,
      parserOpts: { plugins: ["typescript", "jsx"] },
      plugins: [
        [
          "babel-plugin-react-compiler",
          {
            target: REACT_COMPILER_TARGET,
            logger: { logEvent: (_filename: unknown, event: (typeof events)[number]) => events.push(event) },
          },
        ],
      ],
    });
    for (const skip of compilerSkips(events as never)) bails.push(`${rel}:${skip.line} ${skip.reason}`);
    const code = result?.code ?? "";
    for (const match of code.matchAll(/_c\((\d+)\)/g)) totalSlots += Number(match[1]);
  }
  expect(bails).toEqual([]);
  expect(totalSlots).toBeGreaterThan(4500);
});
