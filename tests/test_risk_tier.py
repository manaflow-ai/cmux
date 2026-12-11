"""risk_tier.py grades a pull request low, normal or high, and holds only high (for a person) and takebacks."""
import contextlib
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
# tests/script_module.py, loaded by path: one module object per script file across test files.
_script_module_spec = importlib.util.spec_from_file_location(
    "_script_module", __import__("pathlib").Path(__file__).resolve().parents[1] / "tests" / "script_module.py")
_script_module = importlib.util.module_from_spec(_script_module_spec)
_script_module_spec.loader.exec_module(_script_module)
risk = _script_module.load(ROOT / "scripts/ci/risk_tier.py", "risk_tier")

NEXT = "Packages/macOS/CmuxNext/Sources/"
HEAD = "0123456789abcdef0123456789abcdef01234567"


class ClassifyTests(unittest.TestCase):
    def tier(self, *files, patches=None):
        return risk.classify(list(files), patches).tier

    def test_docs_copy_generated_tests_and_tooling_are_low(self):
        self.assertEqual(self.tier("docs/ci/merge-main.md", "skills/cmux-testing/SKILL.md"), "low")
        self.assertEqual(self.tier(NEXT.replace("Sources", "Tests") + "CmuxNextSidebarTests/RowTests.swift"), "low")
        self.assertEqual(self.tier("cmux-tui/crates/acpmux/tests/hub_integration/offers.rs"), "low")
        self.assertEqual(self.tier(NEXT + "CmuxNextApp/Localizable.xcstrings"), "low")
        self.assertEqual(self.tier("schemas/settings-export/cmux-next.json.sha256"), "low")
        self.assertEqual(self.tier(".claude/settings.json", "tools/x.py"), "low")

    def test_most_app_ui_logic_and_ci_is_normal(self):
        for path in (
            NEXT + "CmuxNextSidebar/SidebarRow.swift",
            "webviews/src/agent-pane/Composer.tsx",
            "webviews/src/agent-session/acpmux/styles.css",
            NEXT + "CmuxNextErrorJournal/ErrorJournal.swift",
            NEXT + "CmuxNextDaemon/DaemonClient.swift",
            NEXT + "CmuxNextTerminal/TerminalInput.swift",
            "cmux-tui/crates/acpmux/src/deliver.rs",
            "cmux-tui/spec/resource-operations-v2.json",
            "schemas/defaults/cmux-next.json",
            "Packages/macOS/CmuxNext/Package.resolved",
            "ghostty",
            ".github/workflows/cmux-next.yml",
            ".github/workflows/ci.yml",
            "scripts/ci/health_report.py",
            "brand-new-dir/thing.swift",
        ):
            with self.subTest(path=path):
                self.assertEqual(self.tier(path), "normal")

    def test_peer_identity_and_code_signature_trust_are_high(self):
        # #29072 changed which time a moved acpmux's signing chain must be valid at, and graded normal.
        for path in (
            "Native/OptChat/optchat-chief/src/code_signature.rs",
            "Native/OptChat/optchat-chief/src/acpmux_peer.rs",
            NEXT + "CmuxNextAgentPane/AcpmuxServerPeer.swift",
            "cmux-tui/crates/cmux-link/src/caller.rs",
            "cmux-tui/crates/cmux-link/src/caller_macos.rs",
            "cmux-tui/crates/cmux-link/src/app_caller.rs",
            NEXT + "CmuxNextBrowser/CEF/SecCodeCEFCodeSignatureChecker.swift",
            NEXT + "CmuxNextBrowser/CEF/CEFCodeSignatureChecking.swift",
            NEXT + "CmuxNextChromiumRuntime/SecCodeChromiumRuntimeSignatureChecker.swift",
            NEXT + "CmuxNextChromiumRuntime/ChromiumRuntimeSignatureChecking.swift",
            NEXT + "CmuxNextApp/AgentTabs+PaneSource.swift",
            NEXT + "CmuxNextAgentPane/AcpmuxEnvironment+Resolve.swift",
            NEXT + "CmuxNextAgentPane/AcpmuxEnvironment+DebugOverride.swift",
            NEXT + "CmuxNextServerHelper/ServerHelperListener.swift",
            NEXT + "CmuxNextServerHelper/ServerHelperProtocol.swift",
            NEXT + "CmuxNextApp/Server/ServerHelperClient.swift",
            "cmux-tui/crates/cmux-computer-use/src/server.rs",
        ):
            with self.subTest(path=path):
                self.assertEqual(risk.classify_path(path), ("high", "peer identity or code-signature trust"))
        # Their tests and fixtures stay low; a file that only mentions a signature stays normal.
        for path, tier in (
            ("Native/OptChat/optchat-chief/tests/acpmux_peer_moved.rs", "low"),
            ("Native/OptChat/optchat-chief/tests/fixtures/nightly-acpmux-signature.bin", "low"),
            ("cmux-tui/crates/cmux-link/src/caller_macos_sign_clone_tests.rs", "low"),
            ("cmux-tui/crates/cmux-pane-protocol/src/token.rs", "normal"),
            ("Native/OptChat/optchat-chief/src/cloud/signature_cache.rs", "normal"),
            # The Computer Use engine's other files; only the worker socket's admission is high.
            ("cmux-tui/crates/cmux-computer-use/src/engine.rs", "normal"),
            # Where the daemon lives and its environment: the executable choice is in +Resolve.
            (NEXT + "CmuxNextAgentPane/AcpmuxEnvironment.swift", "normal"),
        ):
            with self.subTest(path=path):
                self.assertEqual(risk.classify_path(path)[0], tier)

    def test_size_alone_never_raises_the_tier(self):
        path = NEXT + "CmuxNextSidebar/A.swift"
        patch = "\n".join(f"+let line{i} = {i}" for i in range(5000))
        self.assertEqual(self.tier(path, patches={path: patch}), "normal")

    def test_auth_relay_policy_migrations_release_and_the_gate_are_high_at_any_size(self):
        for path in (
            "Packages/Shared/CmuxAuthRuntime/Sources/CmuxAuthRuntime/TokenStores/FileStackTokenStore.swift",
            "Packages/Shared/CMUXAuthCore/Sources/CMUXAuthCore/Models/Session.swift",
            NEXT + "CmuxNextApp/WebAuth/WebAuthSession.swift",
            NEXT + "CmuxNextPopups/WebAuth/WebAuthSessionBroker.swift",
            "web/services/auth/hexclave/verify.ts",
            "cmux.nightly.entitlements",
            NEXT + "CmuxNextControl/ControlAuthorizer.swift",
            NEXT + "CmuxNextControl/ControlPeerAncestry.swift",
            "cmux-tui/crates/chatmux-relay/src/lib.rs",
            "cmux-tui/relays/cloudflare-do/src/index.ts",
            "web/services/relay/forward.ts",
            "web/db/migrations/20260707032007_same_quicksilver/migration.sql",
            "backend/db/drizzle/0042_add.sql",
            "migrations/0001_init.sql",
            NEXT + "CmuxNextSettings/SettingsMigration.swift",
            "web/convex/schema.ts",
            ".github/workflows/release.yml",
            ".github/workflows/nightly-next.yml",
            "scripts/sign-cmux-bundle-helpers.sh",
            "scripts/ci/notarize-nightly-dmg.sh",
            ".github/workflows/sdk-publish-crates.yml",
            NEXT + "CmuxNextUpdater/UpdateDriver.swift",
            ".github/CODEOWNERS",
            ".github/workflows/risk-tier.yml",
            "scripts/ci/risk_tier.py",
        ):
            with self.subTest(path=path):
                self.assertEqual(self.tier(path), "high")

    def test_everything_that_enforces_risk_evidence_is_the_gate(self):
        # gh-merge-green and next-autoland are what refuse a red `risk evidence`; a normal pull
        # request could otherwise drop that refusal with no person looking.
        for path in ("scripts/gh-merge-green", "scripts/ci/next_batch.py", ".github/workflows/risk-tier-tests.yml",
                     "scripts/ci/risk_tier.py", ".github/workflows/risk-tier.yml", ".github/CODEOWNERS"):
            with self.subTest(path=path):
                self.assertEqual(risk.classify_path(path), ("high", "the risk gate itself"))

    # The pre-push hook's trust boundary (docs/contributor-verification.md): the code that decides which check code
    # the hook runs on a push (the web lint and the cmux-next gate, which each pick the reviewed copy or the pushed
    # code), the hook itself, and how its reviewed copy is installed and refreshed. A normal change could make the hook
    # run code a push controls (#34124 finds and closes several such routes). The lint rules themselves stay normal.
    PREPUSH_TRUST = ("scripts/web_lint_prepush.py", "scripts/cmux-next/prepush-gate.py", "scripts/cmux-next/push_range.py",
                     "scripts/git-hooks/pre-push", "scripts/git-hooks/post-merge", "scripts/git-hooks/refresh_checks.py",
                     "scripts/install-git-hooks.sh", "scripts/git-hooks/hook_python.sh",
                     "scripts/git-hooks/merge_python.sh")

    def test_the_pre_push_trust_boundary_is_high(self):
        for path in self.PREPUSH_TRUST:
            with self.subTest(path=path):
                self.assertEqual(risk.classify_path(path), ("high", "the pre-push hook's trust boundary"))
                self.assertEqual(self.tier(path, "webviews/src/app.ts"), "high")

    def test_the_hooks_lint_rules_stay_normal(self):
        # run-check-pieces.py runs `bun run check` by hand and in CI; the hook expands the pieces itself, never runs it.
        for path in ("scripts/cmux-next/check-text-focus-rings.py", "scripts/cmux-next/gen-type-scale.py",
                     "scripts/cmux-next/run-check-pieces.py", "scripts/cmux-next/guardrails.py",
                     "scripts/cmux-next/check-system-blue.py", "webviews/package.json", "config/vite-plus/check.ts",
                     "webviews/scripts/check-design-tokens.ts", "scripts/web-lint.sh"):
            with self.subTest(path=path):
                self.assertEqual(self.tier(path), "normal")

    def test_docs_copy_and_logs_are_low_even_in_a_high_directory(self):
        for path in (
            "docs/vm-identity-edge-auth.md", "docs/remote-tmux-reconnect-auth-acceptance.md",
            "cmux-tui/docs/chatgpt-auth-refresh-remote-lifecycle.md",
            "release-notes/next/highlights/browser-sign-in-and-certificate-warning.md",
            NEXT + "CmuxNextUpdater/Resources/Localizable.xcstrings",
            "services/iroh-relay-minter/README.md", "services/iroh-relay-minter/LICENSE",
            "docs/iroh-v2/evidence/run-1/iroh-v2-auth-test.log",
        ):
            with self.subTest(path=path):
                self.assertEqual(self.tier(path), "low")

    def test_a_delete_moved_out_of_a_test_or_doc_is_still_new_in_product_code(self):
        # The test-cleanup idiom moved into product code is how a new delete reaches users.
        src = NEXT + "CmuxNextHistory/HistoryStore.swift"
        line = "try? FileManager.default.removeItem(at: url)"
        for other in ("Packages/macOS/CmuxNext/Tests/X/HistoryTests.swift", "docs/history.md", "scripts/clean.py"):
            with self.subTest(other=other):
                self.assertEqual(self.tier(src, other, patches={src: "+    " + line, other: "-    " + line}), "high")

    def test_lockfiles_are_normal_even_in_a_high_directory(self):
        for path in ("Cargo.lock", "web/package-lock.json", "bun.lock",
                     "services/iroh-relay-minter/Cargo.lock", "web/services/auth/package-lock.json"):
            with self.subTest(path=path):
                self.assertEqual(self.tier(path), "normal")

    def test_the_batch_lander_workflow_is_the_gate(self):
        self.assertEqual(risk.classify_path(".github/workflows/cmux-next-batch.yml"), ("high", "the risk gate itself"))

    def test_a_top_level_migration_is_high(self):
        self.assertEqual(risk.classify_path("migrations/0002_sessions.sql")[0], "high")

    def test_rust_and_drizzle_deletes_count(self):
        rs = "cmux-tui/crates/cmux-tui-core/src/history.rs"
        for line in ("+    std::fs::remove_file(&path)?;", "+    fs::remove_dir(&dir)?;"):
            with self.subTest(line=line):
                self.assertEqual(self.tier(rs, patches={rs: line}), "high")
        ts = "web/services/sessions/cleanup.ts"
        for line in ("+  await db.delete(sessions).where(eq(sessions.id, id));",
                     "+  await tx.delete(sessions).where(eq(sessions.id, id));"):
            with self.subTest(line=line):
                self.assertEqual(self.tier(ts, patches={ts: line}), "high")

    def test_an_edited_or_moved_delete_is_not_new(self):
        path = "backend/apps/api/src/cleanup.ts"
        edited = "-  await db.execute(`DELETE FROM sessions WHERE id = $1`)\n+  await db.execute(`DELETE FROM sessions WHERE id = $1 AND owner = $2`)"
        self.assertEqual(self.tier(path, patches={path: edited}), "normal")
        other = "backend/apps/api/src/sessions.ts"
        moved = {path: "-  await db.execute(`DELETE FROM sessions WHERE id = $1`)",
                 other: "+  await db.execute(`DELETE FROM sessions WHERE id = $1`)"}
        self.assertEqual(self.tier(path, other, patches=moved), "normal")
        # Moving one delete out and writing a new one in its place is a new delete.
        swapped = {path: "-  await db.execute(`DELETE FROM sessions WHERE id = $1`)\n+  await db.execute(`DELETE FROM tokens`)",
                   other: "+  await db.execute(`DELETE FROM sessions WHERE id = $1`)"}
        self.assertEqual(self.tier(path, other, patches=swapped), "high")
        # One kept, one new: still a new delete.
        grown = edited + "\n+  await db.execute(`DELETE FROM tokens WHERE id = $1`)"
        self.assertEqual(self.tier(path, patches={path: grown}), "high")

    def test_in_memory_purges_nested_scripts_bindings_and_block_comments_are_not_deletes(self):
        cases = {
            "cmux-tui/crates/cmux-tui-core/src/surface.rs": "+        self.purge_surface_side_tables(id);",
            "webviews/src/agent-pane/session.ts": "+  return purgedSession(state);",
            "cmux-tui/scripts/bench-terminal-perf.py": "+    shutil.rmtree(tmp)",
            "cmux-tui/bindings/java/src/main/java/Cmux.java": "+    deleteAllSurfaces();",
            NEXT + "CmuxNextHistory/HistoryStore.swift": "+    /* removeItem(at:) is never called here */",
        }
        for path, line in cases.items():
            with self.subTest(path=path):
                self.assertEqual(self.tier(path, patches={path: line}), "normal")

    def test_scripts_that_only_mention_release_are_not_high(self):
        self.assertEqual(self.tier("scripts/cmux-next/sidebar-rows-perf-release.py"), "low")
        self.assertEqual(self.tier("scripts/ci/nightly_release_notes.py"), "low")
        self.assertEqual(self.tier("scripts/ci/check-design-tokens.sh"), "normal")

    def test_a_new_delete_of_user_data_in_product_code_is_high(self):
        path = NEXT + "CmuxNextHistory/HistoryStore.swift"
        self.assertEqual(self.tier(path, patches={path: "+ try FileManager.default.removeItem(at: url)"}), "high")
        sql = "backend/apps/api/src/cleanup.ts"
        self.assertEqual(self.tier(sql, patches={sql: "+ await db.execute(`DELETE FROM sessions WHERE x`)"}), "high")
        # Removing a delete, mentioning one in a comment, or deleting in a test or a CI script is not.
        self.assertEqual(self.tier(path, patches={path: "- try FileManager.default.removeItem(at: url)"}), "normal")
        self.assertEqual(self.tier(path, patches={path: "+ // removeItem(at:) is never called here"}), "normal")
        test = "Packages/macOS/CmuxNext/Tests/X/HistoryTests.swift"
        self.assertEqual(self.tier(test, patches={test: "+ try FileManager.default.removeItem(at: tmp)"}), "low")
        ci = "scripts/ci/clean.sh"
        self.assertEqual(self.tier(ci, patches={ci: "+ rm -rf build; python -c 'shutil.rmtree(x)'"}), "normal")

    def test_audit_false_highs_grade_below_high(self):
        # The 2026-11-25 audit of open risk:high pull requests: named like a high path, but not one.
        for path in (
            ".github/workflows/nightly-speed.yml", ".github/workflows/billing-nightly.yml",
            ".github/workflows/webviews-sampled-nightly.yml", "scripts/measure/nightly-fresh-launch.sh",
            ".github/workflows/docs-deploy-reusable.yml", "scripts/repo-archive/publish.sh",
            NEXT + "CmuxNextUpdater/GitHubStar/GitHubStarPrompt.swift", NEXT + "CmuxNextUpdater/UpdaterStrings.swift",
            "cmux-next-ios/AppStoreReview/screenshots/en-US/iphone/06-sign-in.png",
            ".github/workflows/auth-refresh-tests.yml", ".github/workflows/vercel-auth-health.yml",
            "cmux-tui/crates/cmux-tui-core/src/login_shell.rs",
            "cmux-tui/crates/cmux-tui/src/localization/auth_token.rs",
            "cmux-tui/relays/cloudflare-do/Cargo.toml", "cmux-tui/crates/cmux-auth-coordinator/Cargo.toml",
            "Native/OptChat/optchat-chief/src/migrate_cloud.rs", "cmux-tui/crates/cmux-migrate/src/plan.rs",
        ):
            with self.subTest(path=path):
                self.assertEqual(self.tier(path), "normal")
        self.assertEqual(self.tier("plans/cmux-next/arch-exceptions/relay-chat-harness-login.json"), "low")

    def test_audit_true_highs_stay_high(self):
        for path in (
            ".github/workflows/nightly.yml", ".github/workflows/nightly-next-tick.yml",
            ".github/workflows/ios-internal-nightly.yml", ".github/workflows/sdk-publish-crates.yml",
            ".github/workflows/mobile-worker-prod-deploy.yml", "scripts/sign-cmux-bundle-helpers.sh",
            NEXT + "CmuxNextUpdater/UpdaterService.swift",
            "cmux-tui/crates/acpmux/src/login.rs", "cmux-tui/crates/cmux-git-cache/src/auth.rs",
            "cmux-tui/relays/cloudflare-do/src/index.ts", "cmux-tui/relays/cloudflare-do/wrangler.toml",
            NEXT + "CmuxNextApp/AppOnboardingServices+ClassicMigration.swift",
            "cmux-tui/crates/acpmux/src/hub/place_migrate.rs", "web/drizzle/0001_x.sql",
            NEXT + "CmuxNextDaemon/Conversations/ChiefSecureStore.swift",
            # The measure and repo-archive exemptions name files: a new release script there stays high.
            "scripts/measure/sign-release.sh", "scripts/measure/nightly-notarize.sh",
            "scripts/measure/publish-nightly.sh", "scripts/repo-archive/sign.sh", "scripts/repo-archive/deploy.sh",
            # Each branch of the auth word: at the path start, a file-name word, a directory.
            "auth/x.ts", "cmux-tui/crates/x/src/oauth_callback.rs", "web/app/sign-in/page.tsx",
            "cmux-tui/crates/x/src/login/mod.rs",
        ):
            with self.subTest(path=path):
                self.assertEqual(self.tier(path), "high")
        # Only an image is spared the auth word; the word inside a longer word is not the auth word.
        self.assertNotEqual(self.tier("web/auth.png"), "high")
        self.assertNotEqual(self.tier("cmux-tui/crates/x/src/author.rs"), "high")

    def test_harness_code_and_own_temp_file_cleanup_are_not_new_deletes(self):
        cases = {
            "webviews/bench/send-pop-frames.bench.ts": "+  rmSync(outDir, { recursive: true, force: true });",
            "cmux-tui/crates/cmux-machine-provider/examples/machine_provider_bench.rs":
                "+    let _ = std::fs::remove_dir_all(&dir);",
            "cmux-tui/frontends/web/e2e/ghostty-terminal.e2e.mjs": "+  fs.rmSync(dir, { recursive: true });",
            "cmux-tui/crates/coord-sim/src/fanin/ramp.rs": "+    std::fs::remove_dir_all(&out)?;",
            "cmux-tui/crates/acpmux/src/settings/write.rs": "+        let _ = std::fs::remove_file(&temp);",
            "cmux-tui/crates/acpmux/src/settings/store.rs": "+        let _ = fs::remove_file(&self.staged);",
            NEXT + "CmuxLiveCode/LiveEngine.swift": "+        defer { try? FileManager.default.removeItem(at: copy) }",
        }
        for path, line in cases.items():
            with self.subTest(path=path):
                self.assertNotEqual(self.tier(path, patches={path: line}), "high")
        rs = "cmux-tui/crates/acpmux/src/settings/write.rs"
        for line in ("+    std::fs::remove_file(&path)?;", "+    std::fs::remove_dir_all(&temp_root_of_user)?;"):
            with self.subTest(line=line):
                self.assertEqual(self.tier(rs, patches={rs: line}), "high")
        swift = NEXT + "CmuxNextHistory/HistoryStore.swift"
        self.assertEqual(self.tier(swift, patches={swift: "+ try FileManager.default.removeItem(at: storeURL)"}), "high")
        mixed = "+    let _ = std::fs::remove_file(&temp); std::fs::remove_dir_all(&user_dir)?;"
        self.assertEqual(self.tier(rs, patches={rs: mixed}), "high")
        self.assertEqual(self.tier(swift, patches={swift: "+ try FileManager.default.removeItem(at: temp)"}), "high")
        self.assertEqual(self.tier(swift, patches={swift: "+ defer { try? FileManager.default.removeItem(at: userDataDir) }"}), "high")
        self.assertEqual(self.tier(rs, patches={rs: "+    std::fs::remove_file(&copy)?;"}), "high")
        self.assertEqual(self.tier("webviews/src/store.ts", patches={"webviews/src/store.ts": "+  await db.delete(chats)"}), "high")

    def test_unlink_bare_remove_and_keychain_deletes_count(self):
        rs = "cmux-tui/crates/cmux-sign-clone-sweep/src/at.rs"
        for line in ("+    let rc = unsafe { libc::unlinkat(dirfd, name.as_ptr(), libc::AT_REMOVEDIR) };",
                     "+    unsafe { libc::unlink(path.as_ptr()) };", "+    remove_file(&path)?;", "+    remove_dir(&dir)?;"):
            with self.subTest(line=line):
                self.assertEqual(self.tier(rs, patches={rs: line}), "high")
        ts = "webviews/src/agent-pane/files.ts"
        self.assertEqual(self.tier(ts, patches={ts: "+  await fs.promises.unlink(file);"}), "high")
        swift = NEXT + "CmuxNextApp/CredentialCache.swift"
        self.assertEqual(self.tier(swift, patches={swift: "+    let status = SecItemDelete(query as CFDictionary)"}), "high")
        # A method or a function named remove_file is not a delete.
        for line in ("+    self.remove_file(id);", "+fn remove_file(&mut self, id: Id) {"):
            with self.subTest(line=line):
                self.assertEqual(self.tier(rs, patches={rs: line}), "normal")

    def test_a_new_privileged_workflow_trigger_is_high(self):
        # 16c570b576 put a cargo cache on pull_request_target: a fork could poison it.
        wf = ".github/workflows/cmux-tui-windows.yml"
        self.assertEqual(self.tier(wf, patches={wf: "+on:\n+  pull_request_target:\n+    branches: [main]"}), "high")
        self.assertEqual(self.tier(wf, patches={wf: "+  workflow_run:"}), "high")
        # Editing a workflow that already has one, or mentioning it, is normal.
        self.assertEqual(self.tier(wf, patches={wf: "+      run: echo pull_request_target is not used"}), "normal")
        self.assertEqual(self.tier(wf, patches={wf: "-  pull_request_target:"}), "normal")
        for inline in ("+on: pull_request_target", "+on: [push, pull_request_target]",
                       "+on: { workflow_run: { workflows: [ci] } }", '+  "pull_request_target":'):
            with self.subTest(line=inline):
                self.assertEqual(self.tier(wf, patches={wf: inline}), "high")
        self.assertEqual(self.tier(wf, patches={wf: "+    if: github.event_name == 'pull_request_target'"}), "normal")
        self.assertEqual(self.tier(wf, patches={wf: "+  push:  # not pull_request_target"}), "normal")

    def test_agent_pane_host_ops_and_allowlists_are_high(self):
        # #22646 added the page op chat.asks.pending, whose handler read another chat's permission
        # asks over the host's own acpmux connection and reached a peer daemon until review caught it.
        # It graded normal by path. What a pane page may make the host do or read is access policy.
        pane = NEXT + "CmuxNextAgentPane/"
        for path in (
            pane + "AgentPageProvider.swift",
            pane + "AcpmuxPaneMethods.swift",
            pane + "AcpmuxPaneMethods+Params.swift",
            pane + "AcpmuxPaneMethods+Answers.swift",
            pane + "AgentPaneEnvironmentRequest.swift",
            pane + "AgentPaneReplyRequest.swift",
            pane + "AgentPaneTransport+Check.swift",
            pane + "AcpmuxPathPolicy.swift",
            pane + "AgentPanePendingAsks.swift",
            pane + "AgentPaneTransport+Frames.swift",
            pane + "AgentPaneGestureIntent.swift",
            pane + "AgentPaneUserGestures.swift",
            pane + "AgentPaneModel+Actions.swift",
            pane + "AgentPaneTransport+RelayedAllow.swift",
            pane + "AgentPaneTransport+PickedFolder.swift",
            pane + "AgentPaneTransport+FullAccess.swift",
            "cmux-tui/crates/cmux-agent-pane-policy/policy.json",
            "cmux-tui/crates/cmux-agent-pane-policy/src/params.rs",
            "cmux-tui/crates/acpmux/src/server/remote_guard.rs",
        ):
            with self.subTest(path=path):
                self.assertEqual(self.tier(path), "high")

    def test_ordinary_agent_pane_ui_and_policy_tests_stay_below_high(self):
        pane = NEXT + "CmuxNextAgentPane/"
        for path in (pane + "AgentPaneView.swift", pane + "AgentPageProvider+Scroll.swift",
                     pane + "AgentPaneModel+Composer.swift", pane + "AgentPaneTransportPacer.swift"):
            with self.subTest(path=path):
                self.assertEqual(self.tier(path), "normal")
        for path in ("cmux-tui/crates/cmux-agent-pane-policy/tests/cases/params.json",
                     "cmux-tui/crates/cmux-agent-pane-policy/tests/swift.rs",
                     "cmux-tui/crates/acpmux/tests/remote_guard.rs"):
            with self.subTest(path=path):
                self.assertEqual(self.tier(path), "low")

    def test_audit_sample_of_real_pull_requests(self):
        # Each case is a merged pull request from the audit (docs/ci/risk-tiers.md), with its files.
        cases = {
            # Migration deployed before it was applied: every Cloud VM create failed for ~7h.
            16397: ("high", ["web/db/migrations/20261001000000_coderouter_vm_pool_initialization/migration.sql",
                             "web/db/schema.ts", "web/services/coderouter/repository.ts",
                             "web/tests/coderouter-vm-scope-db-behavior.test.ts"]),
            # Cookie gate change: signed-in users looped between sign-in and the dashboard in prod.
            12121: ("high", ["web/app/[locale]/dashboard/layout.tsx", "web/app/lib/dashboard-auth.ts",
                             "web/app/lib/dashboard-session.ts", "web/proxy.ts",
                             "web/tests/dashboard-layout.test.tsx"]),
            # Signed dev channel: every DEV Release compile step failed after it.
            18817: ("high", [".github/workflows/cmux-next-dev-daily.yml", ".github/workflows/cmux-next.yml",
                             "cmux.next-dev.entitlements", "docs/cmux-next/dev-daily.md",
                             "scripts/cmux-next/check-cmux-scheme-compile.sh",
                             "scripts/cmux-next/update-dev-daily.sh"]),
            # A caller sent params the existing host policy refused (P1, local chats broke). The
            # policy itself didn't change, so no path rule sees it: normal, caught by its fix.
            20644: ("normal", ["webviews/src/agent-session/acpmux/direct.ts",
                               "webviews/src/agent-session/acpmux/sessionPages.ts",
                               "webviews/test/agent-pane-session-pages.test.ts"]),
            # Unclosed CSS rule: chat pages rendered unstyled. Cosmetic, reverted in minutes.
            19473: ("normal", ["webviews/src/agent-session/acpmux/App.tsx",
                               "webviews/src/agent-session/acpmux/Localizable.xcstrings",
                               "webviews/src/agent-session/acpmux/conversation/conversation.css",
                               "webviews/src/agent-session/acpmux/generated/strings.json",
                               "webviews/test/artifact-panel.test.tsx"]),
            # A stale vendor/bonsplit pin: main stopped compiling, fixed forward the same day.
            16319: ("normal", ["cmux-tui/crates/cmux-tui-core/src/journal_ingress.rs",
                               "cmux-tui/crates/cmux-tui-core/src/resource_router/content.rs", "vendor/bonsplit"]),
            # A default flip behind a setting: undo is the setting.
            21686: ("normal", [NEXT + "CmuxNextSettings/NowPlayingSettings.swift", "schemas/defaults/cmux-next.json",
                               NEXT + "CmuxNextSettings/Localizable.xcstrings",
                               "Packages/macOS/CmuxNext/Tests/CmuxNextSettingsTests/NowPlayingSettingTests.swift"]),
            # CI wiring: the old rules made this high; a bad line here is one revert away.
            21971: ("normal", [".github/workflows/ci-guards.yml", ".github/workflows/cmux-next-media.yml",
                               "scripts/ci/media_module_cache_stamp.py", "tests/test-execution.toml",
                               "tests/test_ci_media_module_cache_stamp.py"]),
            # Docs only.
            21950: ("low", ["cmux-tui/spec/commands.md"]),
        }
        for number, (expected, files) in cases.items():
            with self.subTest(pr=number):
                self.assertEqual(self.tier(*files), expected)

    def test_replay_misgrades_stay_out_of_high(self):
        # From the replay over feat-cmux-next: names that look like release or relay work but aren't.
        for path, expected in (
            ("scripts/cmux-next/media/publish.py", "normal"),
            (NEXT + "CmuxNextUpdater/Share/ShareCmuxView.swift", "normal"),
            (NEXT + "CmuxNextUpdater/UpdateIndicatorView.swift", "normal"),
            (NEXT + "CmuxNextUpdater/Resources/Localizable.xcstrings", "low"),
            ("services/iroh-relay-minter/LICENSE", "low"),
            (NEXT + "CmuxNextUpdater/UpdateDriver.swift", "high"),
        ):
            with self.subTest(path=path):
                self.assertEqual(self.tier(path), expected)

    def test_an_update_channel_setting_is_normal_and_the_update_path_stays_high(self):
        # Leo, 2026-10-21: a settings-only channel toggle that reuses the signed feeds is normal;
        # updater install, signing and feed-verification code stays high.
        setting = ("Packages/macOS/CmuxUpdater/Sources/CmuxUpdaterCore/UpdateRing.swift",
                   NEXT + "CmuxNextUpdater/UpdatePreferences.swift",
                   NEXT + "CmuxNextSettings/UpdatesSettings.swift",
                   NEXT + "CmuxNextSettings/Schema/SettingsSchema+Updates.generated.swift",
                   "schemas/settings/source/updates.json", "schemas/settings/settings-schema.json",
                   NEXT + "CmuxNextSettings/Localizable.xcstrings")
        self.assertEqual(self.tier(*setting), "normal")
        # UpdateTrack decides whether Sparkle runs at all, so it is the update path, not a setting.
        for path in ("UpdateTrack.swift", "AppcastParser.swift", "AppcastSelector.swift", "UpdateProber.swift",
                     "UpdaterService+Flow.swift",
                     "UpdateInstallPreflight.swift", "RollbackSwap.swift", "UpdateTransfer.swift"):
            with self.subTest(path=path):
                self.assertEqual(self.tier(*setting, NEXT + "CmuxNextUpdater/" + path), "high")

    def test_the_cmux_updater_package_is_the_update_path(self):
        # Signature verification, the feed resolver, the Sparkle driver and the install code must never
        # grade normal; only the ring above is a setting. Its tests stay low.
        updater = "Packages/macOS/CmuxUpdater/"
        for path in ("Sources/CmuxUpdaterCore/ChannelSwitch/AppSignatureVerification.swift",
                     "Sources/CmuxUpdater/ChannelSwitch/SecurityAppSignatureInspector.swift",
                     "Sources/CmuxUpdaterCore/ChannelSwitch/AppChannelSwitcher.swift",
                     "Sources/CmuxUpdaterCore/UpdateFeedResolver.swift",
                     "Sources/CmuxUpdater/UpdateDriver.swift",
                     "Sources/CmuxUpdater/UpdateDriver+SPUUpdaterDelegate.swift",
                     "Sources/CmuxUpdater/UpdateDriver+BackgroundInstall.swift",
                     "Sources/CmuxUpdater/UpdateController+InstallAttempt.swift",
                     "Sources/CmuxUpdater/UpdateController+BackgroundInstall.swift",
                     "Sources/CmuxUpdaterCore/InstallWatchdog.swift",
                     "Package.swift"):
            with self.subTest(path=path):
                self.assertEqual(self.tier(updater + path), "high")
        self.assertEqual(self.tier(updater + "Sources/CmuxUpdaterCore/UpdateRing.swift"), "normal")
        self.assertEqual(self.tier(updater + "Tests/CmuxUpdaterCoreTests/UpdateFeedResolverTests.swift"), "low")

    def test_highest_path_wins(self):
        self.assertEqual(self.tier("docs/x.md", NEXT + "CmuxNextSidebar/A.swift",
                                   NEXT + "CmuxNextUpdater/Feed.swift"), "high")
        self.assertEqual(self.tier("docs/x.md", NEXT + "CmuxNextSidebar/A.swift"), "normal")

    def test_split_diff_keys_hunks_by_new_path(self):
        diff = ("diff --git a/a.swift b/a.swift\n--- a/a.swift\n+++ b/a.swift\n@@ -1 +1 @@\n-x\n+y\n"
                "diff --git a/b.md b/b.md\nnew file\n--- /dev/null\n+++ b/b.md\n@@ -0,0 +1 @@\n+z\n")
        self.assertEqual(risk.split_diff(diff), {"a.swift": "@@ -1 +1 @@\n-x\n+y", "b.md": "@@ -0,0 +1 @@\n+z"})


RS = "cmux-tui/crates/cmux-tui-core/src/history.rs"
CLEANUP = "        std::fs::remove_dir_all(&dir).unwrap();"


def hunk(old, new, lines):
    """A unified diff hunk at these start lines; each line is (" ", "+" or "-") + text."""
    return f"@@ -{old},{sum(l[0] != '+' for l in lines)} +{new},{sum(l[0] != '-' for l in lines)} @@\n" + "\n".join(lines)


def context(text):
    return [" " + line for line in text.split("\n")]


class RustTestModuleTests(unittest.TestCase):
    """A delete inside a Rust `#[cfg(test)] mod` is test code, like a file under tests/. Where that
    can't be known, an added delete counts and a removed one doesn't pay for another."""

    def tier(self, patch, sources=None, base_sources=None, path=RS):
        return risk.classify([path], {path: patch}, sources, base_sources).tier

    def around(self, opening):
        """A hunk from line 1 adding the cleanup line below these lines, then a closing brace."""
        return hunk(1, 1, context(opening) + ["+" + CLEANUP, " }"])

    def test_a_delete_in_an_inline_test_module_is_not_new(self):
        self.assertEqual(self.tier(hunk(1, 1, context("fn load() {}\n\n#[cfg(test)]\nmod tests {\n    use super::*;")
                                         + ["+", "+    #[test]", "+    fn cleans_up() {", "+        let dir = tempdir();",
                                            "+" + CLEANUP, "+    }", " }"])), "normal")
        for opening in ("#[cfg(test)]\n/// Tests.\n\n#[allow(dead_code)]\npub(crate) mod tests {",
                        "#[cfg(test)] mod tests {", "#[cfg( test )]\n#[path = \"x\"]\nmod tests {",
                        "#[cfg(all(test, unix))]\nmod tests {",
                        "#[cfg(test)]\n/** Tests. */\nmod tests {", "#[cfg(test)]\n/**\n * Tests.\n */\nmod tests {",
                        "#[cfg(test)] /* a */ /* b /* c */ */ mod tests {", "#[cfg(test)]\n/* x */ #[allow(dead_code)]\nmod tests {", "#[cfg(all(target_os = \"macos\", not(windows), test))]\nmod tests {"):
            with self.subTest(opening=opening):
                self.assertEqual(self.tier(self.around(opening)), "normal")
        # A new file whose test module holds the cleanup.
        self.assertEqual(self.tier("@@ -0,0 +1,4 @@\n+#[cfg(test)]\n+mod tests {\n+" + CLEANUP + "\n+}"), "normal")

    def test_the_same_delete_outside_the_test_module_is_new(self):
        # After the module closes, in the same hunk.
        patch = hunk(1, 1, context("#[cfg(test)]\nmod tests {\n    fn helper() { let s = \"}\"; }\n}")
                     + ["+", "+fn prune(dir: &Path) {", "+" + CLEANUP, "+}", " fn other() {}"])
        self.assertEqual(self.tier(patch), "high")
        # Another hunk of the file, with no module above it.
        self.assertEqual(self.tier(self.around("#[cfg(test)]\nmod tests {") + "\n"
                                   + hunk(80, 81, context("fn prune() {\n    let x = 1;") + ["+" + CLEANUP, " }"])), "high")
        # `#[cfg(test)]` on something else, a plain `mod tests`, or a cfg that isn't test-only, is product code.
        for opening in ("#[cfg(test)]\nfn helper() {}\nmod store {", "mod tests {", "#[cfg(not(test))]\nmod tests {",
                        "#[cfg(any(test, unix))]\nmod tests {", "#[cfg(all(unix, feature = \"test\"))]\nmod tests {",
                        "#[cfg(all(unix /*,test,*/))]\nmod tests {", "#[cfg(all(unix, feature = \"a,test,b\"))]\nmod tests {",
                        "#[cfg(all(any(test, unix), test2))]\nmod tests {",
                        "#[cfg_attr(\n    test,\n    allow(dead_code))]\nmod tests {", "#[cfg(test)]\nmod tests\n{"):
            with self.subTest(opening=opening):
                self.assertEqual(self.tier(self.around(opening)), "high")

    def test_braces_in_strings_chars_and_comments_do_not_close_the_module(self):
        body = ["#[cfg(test)]", "mod tests {", "    fn a<'a>(x: &'a str) -> char { '}' }",
                "    // } a comment", "    /* } /* nested } */ } */", '    const S: &str = "}\\"}";',
                '    const R: &str = r#"} "} "#;', '    const M: &str = "line one }', '    } line two";',
                "    fn b() { if true { match 1 { _ => {} } } }"]
        patch = hunk(1, 1, context("\n".join(body)) + ["+" + CLEANUP, " }"])
        self.assertEqual(self.tier(patch), "normal")
        # Unbalanced on purpose: one brace too many closes the module before the delete.
        self.assertEqual(self.tier(patch.replace("{} } } }", "{} } } } }")), "high")

    def test_a_comment_that_ends_before_code_ends_the_attribute_search(self):
        # The comment closes on a line that goes on with another item, so the attribute was that item's.
        self.assertEqual(self.tier(self.around("#[cfg(test)]\n/* comment\n*/ fn helper() {}\nmod production {")), "high")
        self.assertEqual(self.tier(self.around("#[cfg(test)]\n/* a /* b\n*/ */ fn helper() {}\nmod production {")), "high")
        self.assertEqual(self.tier(self.around("#[cfg(test)]\n/* comment\n*/ mod tests {")), "normal")

    def test_raw_c_strings_and_escaped_chars_do_not_hide_the_module_end(self):
        for line in ('    const C: &CStr = cr#"a " { b"#;', "    const T: (char, char) = ('\\'', '{');",
                     "    const U: char = '\\u{7B}'; const X: u8 = b'\\x7b';"):
            with self.subTest(line=line):
                patch = hunk(1, 1, context("#[cfg(test)]\nmod tests {\n" + line + "\n}\nfn prune(dir: &Path) {")
                             + ["+" + CLEANUP, " }"])
                self.assertEqual(self.tier(patch), "high")
                inside = hunk(1, 1, context("#[cfg(test)]\nmod tests {\n" + line) + ["+" + CLEANUP, " }"])
                self.assertEqual(self.tier(inside), "normal")

    def test_a_raw_string_ends_at_its_quote_even_after_a_backslash(self):
        patch = hunk(1, 1, context("#[cfg(test)]\nmod tests {\n    const S: &str = r\"\\\";\n}\nfn prune(dir: &Path) {")
                     + ["+" + CLEANUP, " }"])
        self.assertEqual(self.tier(patch), "high")

    def test_code_on_the_lines_that_close_or_open_the_module_is_product_code(self):
        # The module closes and a product function opens on one line.
        patch = hunk(1, 1, context("#[cfg(test)]\nmod tests {\n} fn prune(dir: &Path) {") + ["+" + CLEANUP, " }"])
        self.assertEqual(self.tier(patch), "high")
        for line in ("mod tests { fn a() {} } fn b() { " + CLEANUP.strip() + " }",
                     "mod tests { } " + CLEANUP.strip()):
            with self.subTest(line=line):
                self.assertEqual(self.tier(hunk(1, 1, [" #[cfg(test)]", "+" + line])), "high")

    def test_a_hunk_that_starts_below_line_1_needs_the_file_on_its_side(self):
        source = "\n".join(["fn prune() {}", "", "#[cfg(test)]", "mod tests {", "    use super::*;", "",
                            "    #[test]", "    fn one() {", "        let dir = tempdir();", "    }", "",
                            "    #[test]", "    fn two() {", "        let dir = tempdir();", CLEANUP, "    }", "}", "",
                            "fn after() {", CLEANUP, "}"])
        patch = hunk(9, 9, context("        let dir = tempdir();\n    }")
                     + ["+", "+    #[test]", "+    fn two() {", "+        let dir = tempdir();", "+" + CLEANUP, "+    }", " }"])
        # Unknown without the file, as when the read fails or the cap is reached: it counts.
        self.assertEqual(self.tier(patch), "high")
        self.assertEqual(self.tier(patch, {RS: source}), "normal")
        # A file whose lines don't match the patch, or the same line after the module, still counts.
        self.assertEqual(self.tier(patch, {RS: source.replace("fn two", "fn three")}), "high")
        after = hunk(16, 18, context("\nfn after() {") + ["+" + CLEANUP, " }"])
        self.assertEqual(self.tier(after, {RS: source}), "high")

    def test_the_file_overrules_a_hunk_that_starts_inside_a_string(self):
        # Read alone, this hunk sees a test module in the middle of a multi-line string.
        source = "\n".join(["const DOC: &str = \"", "#[cfg(test)]", "mod tests {", "\";", "fn prune() {", CLEANUP, "}"])
        patch = hunk(2, 2, context("#[cfg(test)]\nmod tests {\n\";\nfn prune() {") + ["+" + CLEANUP, " }"])
        self.assertEqual(self.tier(patch), "high")
        self.assertEqual(self.tier(patch, {RS: source}), "high")

    def test_a_removed_test_cleanup_does_not_pay_for_a_new_product_delete(self):
        base = "\n".join(["#[cfg(test)]", "mod tests {", "    fn a() {", CLEANUP, "    }", "}", "fn prune() {",
                          "    let x = 1;", "}"])
        head = base.replace("fn prune() {\n    let x = 1;", "fn prune() {\n    let x = 1;\n" + CLEANUP)
        head = head.replace("    fn a() {\n" + CLEANUP, "    fn a() {\n" + CLEANUP + " // again")
        patch = (hunk(3, 3, context("    fn a() {") + ["-" + CLEANUP, "+" + CLEANUP + " // again", "     }"]) + "\n"
                 + hunk(7, 7, context("fn prune() {\n    let x = 1;") + ["+" + CLEANUP, " }"]))
        for sources, base_sources in ((None, None), ({RS: head}, None), ({RS: head}, {RS: base})):
            with self.subTest(head=sources is not None, base=base_sources is not None):
                self.assertEqual(self.tier(patch, sources, base_sources), "high")

    def test_a_removed_cleanup_on_a_module_edge_line_does_not_pay_for_a_new_product_delete(self):
        # The edge lines hold test code too: removing one pays for nothing, while adding one still counts.
        one_line = "mod tests { fn cleanup(dir: &str) { std::fs::remove_dir_all(dir).unwrap(); } }"
        base = "\n".join(["#[cfg(test)]", one_line, "fn prune(dir: &str) {", "    let x = 1;", "}"])
        head = "\n".join(["fn prune(dir: &str) {", "    let x = 1;", "    std::fs::remove_dir_all(dir).unwrap();", "}"])
        patch = hunk(1, 1, ["-#[cfg(test)]", "-" + one_line] + context("fn prune(dir: &str) {\n    let x = 1;")
                     + ["+    std::fs::remove_dir_all(dir).unwrap();", " }"])
        for base_sources in (None, {RS: base}):
            with self.subTest(base=base_sources is not None):
                self.assertEqual(self.tier(patch, {RS: head}, base_sources), "high")
        closing = "} fn cleanup(dir: &str) { std::fs::remove_dir_all(dir).unwrap(); }"
        base = "\n".join(["#[cfg(test)]", "mod tests {", "    fn a() {}", closing, "fn prune(dir: &str) {",
                           "    let x = 1;", "}"])
        head = "\n".join(["#[cfg(test)]", "mod tests {", "    fn a() {}", "}", "fn prune(dir: &str) {",
                           "    let x = 1;", "    std::fs::remove_dir_all(dir).unwrap();", "}"])
        patch = hunk(1, 1, context("#[cfg(test)]\nmod tests {\n    fn a() {}") + ["-" + closing, "+}"]
                     + context("fn prune(dir: &str) {\n    let x = 1;") + ["+    std::fs::remove_dir_all(dir).unwrap();", " }"])
        self.assertEqual(self.tier(patch, {RS: head}, {RS: base}), "high")

    def test_a_removed_cleanup_under_a_test_cfg_the_reader_does_not_take_pays_for_nothing(self):
        # A test-only module in a form the module reader doesn't take is not shown to be product code.
        head_prune = ["fn prune(dir: &str) {", "    let x = 1;", "    std::fs::remove_dir_all(dir).unwrap();", "}"]
        for attribute in (["#[cfg(all(test, any(unix, windows)))]"], ["#[cfg(", "    test", ")]"],
                          ["#[cfg_attr(test, allow(dead_code))]"]):
            with self.subTest(attribute=attribute):
                base = "\n".join(attribute + ["mod tests {", "    fn cleanup(dir: &str) {",
                                               "        std::fs::remove_dir_all(dir).unwrap();", "    }", "}",
                                               "fn prune(dir: &str) {", "    let x = 1;", "}"])
                head = "\n".join(attribute + ["mod tests {", "    fn cleanup(dir: &str) {", "    }", "}"] + head_prune)
                n = len(attribute)
                patch = (hunk(n + 2, n + 2, context("    fn cleanup(dir: &str) {")
                              + ["-        std::fs::remove_dir_all(dir).unwrap();", "     }"]) + "\n"
                         + hunk(n + 7, n + 6, context("fn prune(dir: &str) {\n    let x = 1;")
                                + ["+    std::fs::remove_dir_all(dir).unwrap();", " }"]))
                self.assertEqual(self.tier(patch, {RS: head}, {RS: base}), "high")

    def test_a_test_module_inside_macro_tokens_is_product_code(self):
        # A macro can take `#[cfg(test)] mod m { ... }` as tokens and emit the module without the cfg.
        body = ["    #[cfg(test)]", "    mod generated {", "        fn clean(p: &str) {",
                "            std::fs::remove_dir_all(p).unwrap();", "        }", "    }"]
        for opening, closing in (("emit! {", "}"), ("emit!(", ");"), ("macro_rules! emit {", "}"),
                                 ("fn f() {", "}")):
            with self.subTest(opening=opening):
                lines = [opening] + body + [closing]
                patch = f"@@ -0,0 +1,{len(lines)} @@\n" + "\n".join("+" + line for line in lines)
                self.assertEqual(self.tier(patch, {RS: "\n".join(lines)}), "high")
        # Inside a plain module body, the test module still counts.
        lines = ["mod outer { // the outer module"] + body + ["}"]
        patch = f"@@ -0,0 +1,{len(lines)} @@\n" + "\n".join("+" + line for line in lines)
        self.assertEqual(self.tier(patch, {RS: "\n".join(lines)}), "normal")

    def test_an_edited_rust_delete_is_not_new_when_the_base_shows_it_was_product_code(self):
        base = "\n".join(["use std::fs;", "", "fn prune(dir: &Path) {", "    fs::remove_dir_all(dir).ok();", "}"])
        head = base.replace("remove_dir_all(dir).ok()", "remove_dir_all(dir)?")
        patch = hunk(3, 3, context("fn prune(dir: &Path) {") + ["-    fs::remove_dir_all(dir).ok();",
                                                                  "+    fs::remove_dir_all(dir)?;", " }"])
        self.assertEqual(self.tier(patch, {RS: head}, {RS: base}), "normal")
        # Without the base file, a removed line below line 1 can't be shown to be product code.
        self.assertEqual(self.tier(patch, {RS: head}), "high")

    def test_a_declared_test_module_file_is_still_graded_as_product_code(self):
        # `#[cfg(test)] mod cleanup;` inside `mod nested` names nested/cleanup.rs, and a #[path] can make the
        # same file product code: a declaration exempts no file.
        lib = "cmux-tui/crates/cmux-tui-core/src/lib.rs"
        child = "cmux-tui/crates/cmux-tui-core/src/cleanup.rs"
        patches = {lib: hunk(1, 1, context("pub mod cleanup;\nmod nested {") + ["+    #[cfg(test)]", "+    mod cleanup;", " }"]),
                   child: "@@ -0,0 +1 @@\n+" + CLEANUP}
        self.assertEqual(risk.classify([lib, child], patches).tier, "high")

    def test_pr_mode_reads_rust_files_that_add_or_remove_a_delete_on_their_side(self):
        calls = []

        def fake_run(args, attempts=3):
            calls.append(args[-1])
            return "fn x() {}\n"

        def fake_json(*args):
            return {"sha": "b" * 40} if "compare" in args[1] else {"head": {"sha": HEAD}, "base": {"sha": "c" * 40}}

        entries = [
            {"filename": RS, "status": "modified", "patch": hunk(1, 1, [" fn x() {}", "+" + CLEANUP])},
            {"filename": "cmux-tui/crates/a/src/b.rs", "status": "modified", "patch": hunk(1, 1, [" fn x() {}", "+    let y = 1;"])},
            {"filename": "cmux-tui/crates/a/tests/c.rs", "status": "modified", "patch": hunk(1, 1, [" fn x() {}", "+" + CLEANUP])},
            {"filename": "cmux-tui/crates/a/src/new.rs", "status": "renamed", "previous_filename": "cmux-tui/crates/a/src/old.rs",
             "patch": hunk(5, 5, [" fn x() {", "-" + CLEANUP, " }"])},
        ]
        saved = risk.gh_run, risk.gh_json, risk.gh_items
        risk.gh_run, risk.gh_json, risk.gh_items = fake_run, fake_json, lambda endpoint: entries
        try:
            with tempfile.TemporaryDirectory() as tmp:
                out = Path(tmp) / "out"
                with contextlib.redirect_stdout(io.StringIO()):
                    risk.main(["pr", "--repo", "o/r", "--number", "1", "--github-output", str(out)])
                self.assertIn("tier=high", out.read_text())
        finally:
            risk.gh_run, risk.gh_json, risk.gh_items = saved
        self.assertEqual(sorted(calls), sorted([f"repos/o/r/contents/{RS}?ref={HEAD}",
                                                f"repos/o/r/contents/cmux-tui/crates/a/src/old.rs?ref={'b' * 40}"]))


class RecentRevertTests(unittest.TestCase):
    """A pull request that takes back another pull request's change from the last week is high."""

    def git(self, repo, *args, when=None):
        env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t",
                   GIT_COMMITTER_EMAIL="t@t")
        if when is not None:
            env["GIT_COMMITTER_DATE"] = env["GIT_AUTHOR_DATE"] = f"{int(when)} +0000"
        return subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True, text=True, env=env).stdout

    def test_deleted_ranges_follow_the_base_side_line_numbers(self):
        patch = "@@ -3,4 +3,3 @@\n ctx\n-gone a\n-gone b\n ctx\n@@ -20,2 +19,2 @@\n-old\n+new\n ctx"
        self.assertEqual(risk.deleted_ranges(patch), [(4, 5), (20, 20)])

    def test_undoes_needs_the_added_lines_gone_and_the_replaced_lines_back(self):
        commit = "@@ -1,2 +1,2 @@\n-old effect\n+keyed effect\n ctx"
        self.assertTrue(risk.undoes("@@ -1,2 +1,2 @@\n-keyed effect\n+old effect\n ctx", commit))
        # Rewriting the new line into something else is ordinary editing.
        self.assertFalse(risk.undoes("@@ -1,2 +1,2 @@\n-keyed effect\n+keyed effect v2\n ctx", commit))
        # Moving the new lines elsewhere in the file is not taking them back.
        self.assertFalse(risk.undoes("@@ -1,3 +1,1 @@\n-.a{}\n-.b{}\n ctx\n@@ -40 +38,3 @@\n+.a{}\n+.b{}\n ctx",
                                     "@@ -1 +1,3 @@\n+.a{}\n+.b{}\n ctx"))
        # Moving them to another file is not taking them back either.
        self.assertFalse(risk.undoes("@@ -1,3 +1,1 @@\n-.a{}\n-.b{}\n ctx", "@@ -1 +1,3 @@\n+.a{}\n+.b{}\n ctx",
                                     frozenset({".a{}", ".b{}"})))
        # A pure addition taken out again is a revert.
        self.assertTrue(risk.undoes("@@ -1,3 +1,1 @@\n-.a{}\n-.b{}\n ctx", "@@ -1 +1,3 @@\n+.a{}\n+.b{}\n ctx"))

    def test_a_reflowed_list_does_not_take_back_the_line_it_rewraps(self):
        # PR #38436 (2026-11-08): two exports added to a `pub use listen::{...}` list made rustfmt rewrap it.
        # #37363 had added the line `verify_session_socket_directory,`; after the rewrap that name sits on a
        # longer line, so line matching read the PR as taking #37363 back and held it.
        commit = ("@@ -2746,6 +2746,7 @@ mod listen;\n pub use listen::{\n"
                  "     connect_session_socket, prepare_socket_parent, serve, serve_bound, serve_paused,\n"
                  "+    verify_session_socket_directory,\n };")
        pr = ("@@ -2769,11 +2769,13 @@ mod listen;\n pub use listen::{\n"
              "-    connect_session_socket, prepare_socket_parent, serve, serve_bound, serve_paused,\n"
              "-    verify_session_socket_directory,\n"
              "+    connect_session_socket, prepare_socket_parent, remove_socket_start_lock, serve, serve_bound,\n"
              "+    serve_paused, socket_start_lock_path, verify_session_socket_directory,\n };")
        self.assertFalse(risk.undoes(pr, commit))
        # Really deleting the line still takes it back.
        self.assertTrue(risk.undoes("@@ -2769,3 +2769,2 @@\n pub use listen::{\n"
                                    "-    verify_session_socket_directory,\n };", commit))
        # A line that loses a token is not a reflow: `foo(a, b)` to `foo(a)`, then back, is a revert.
        shortened = "@@ -1,2 +1,2 @@\n-    foo(a, b);\n+    foo(a);\n ctx"
        self.assertTrue(risk.undoes("@@ -1,2 +1,2 @@\n-    foo(a);\n+    foo(a, b);\n ctx", shortened))
        widened = "@@ -1,2 +1,2 @@\n-    foo(a);\n+    foo(a, b);\n ctx"
        self.assertTrue(risk.undoes("@@ -1,2 +1,2 @@\n-    foo(a, b);\n+    foo(a);\n ctx", widened))

    def test_a_reworded_line_is_an_edit_not_a_takeback(self):
        # PR #54943 (2026-11-25) reworded the skills index row #53846 had added; the row stays, in new words.
        commit = ("@@ -57,6 +57,7 @@\n | Edit cmux's own web UI while it runs | [cmux-live](cmux-live/SKILL.md) |\n"
                  "+| Doing UI work: frames show in the chat on their own, `look` to check, Try it on at turn end"
                  " | [cmux-ui-preview](cmux-ui-preview/SKILL.md) |\n ")
        pr = ("@@ -57,3 +57,3 @@\n | Edit cmux's own web UI while it runs | [cmux-live](cmux-live/SKILL.md) |\n"
              "-| Doing UI work: frames show in the chat on their own, `look` to check, Try it on at turn end"
              " | [cmux-ui-preview](cmux-ui-preview/SKILL.md) |\n"
              "+| Doing UI work: live mode, a preview tab cmux pictures before and after each turn, how to try it at"
              " turn end | [cmux-ui-preview](cmux-ui-preview/SKILL.md) |\n ")
        self.assertFalse(risk.undoes(pr, commit))
        # Deleting the row with nothing in its place still takes it back.
        self.assertTrue(risk.undoes("@@ -57,3 +57,2 @@\n | Edit cmux's own web UI while it runs |\n"
                                    "-| Doing UI work: frames show in the chat on their own, `look` to check, Try it on"
                                    " at turn end | [cmux-ui-preview](cmux-ui-preview/SKILL.md) |\n ", commit))
        # So does replacing it with an unrelated line of the pull request's own.
        self.assertTrue(risk.undoes("@@ -57,3 +57,3 @@\n ctx\n"
                                    "-| Doing UI work: frames show in the chat on their own, `look` to check, Try it on"
                                    " at turn end | [cmux-ui-preview](cmux-ui-preview/SKILL.md) |\n"
                                    "+| Forum posts: read and reply | [cmux-forum](cmux-forum/SKILL.md) |\n ", commit))
        # Putting back the wording the commit replaced is still a revert.
        replaced = ("@@ -1,2 +1,2 @@\n-| Doing UI work: open the preview pane by hand |\n"
                    "+| Doing UI work: frames show in the chat on their own |\n ctx")
        self.assertTrue(risk.undoes("@@ -1,2 +1,2 @@\n-| Doing UI work: frames show in the chat on their own |\n"
                                    "+| Doing UI work: open the preview pane by hand |\n ctx", replaced))

    def test_a_duplicate_dropped_beside_the_entry_that_stays_is_not_a_takeback(self):
        # PR #50003 (2026-11-25) dropped #54487's `cmux-deadline.workspace = true`, a second key for the
        # dependency already declared with features, and folded its comment into that entry.
        commit = ("@@ -136,6 +136,8 @@\n cmux-tag-cache.workspace = true\n"
                  "+# One deadline per wait (daemon/watchdog.rs: a hello waits until systemd's own limit).\n"
                  "+cmux-deadline.workspace = true\n cmux-supervise-core.workspace = true")
        pr = ("@@ -99,4 +99,5 @@\n cmux-json.workspace = true\n"
              "-# Deadlines on silence since the last progress, not a wall clock (peer frame writes, mesh reads).\n"
              "+# Deadlines on silence since the last progress, not a wall clock (peer frame writes, mesh reads),\n"
              "+# and one deadline per wait (daemon/watchdog.rs: a hello waits until systemd's own limit).\n"
              " cmux-deadline = { workspace = true, features = [\"tokio\"] }\n"
              "@@ -136,8 +137,6 @@\n cmux-tag-cache.workspace = true\n"
              "-# One deadline per wait (daemon/watchdog.rs: a hello waits until systemd's own limit).\n"
              "-cmux-deadline.workspace = true\n cmux-supervise-core.workspace = true")
        self.assertFalse(risk.undoes(pr, commit))
        # With no other entry left, dropping them is a takeback.
        self.assertTrue(risk.undoes("@@ -136,8 +136,6 @@\n cmux-tag-cache.workspace = true\n"
                                    "-# One deadline per wait (daemon/watchdog.rs: a hello waits until systemd's own limit).\n"
                                    "-cmux-deadline.workspace = true\n cmux-supervise-core.workspace = true", commit))

    def test_a_short_line_is_not_still_said_by_a_long_unrelated_one(self):
        # Review F1 on #55358: `let x = 1;` taken back beside `let x = compute(a, b, 1);` is still a takeback.
        commit = "@@ -1,2 +1,3 @@\n ctx\n+    let x = 1;\n ctx"
        pr = "@@ -1,4 +1,3 @@\n ctx\n-    let x = 1;\n     let x = compute(a, b, 1);\n ctx"
        self.assertTrue(risk.undoes(pr, commit))
        # A line replaced by a much longer one that merely shares half its words is not a reword of it.
        summed = "@@ -1,2 +1,3 @@\n ctx\n+    let total = sum(a);\n ctx"
        reword = "@@ -1,3 +1,3 @@\n ctx\n-    let total = sum(a);\n+    let total_count = sum(x, y, z, w, v, u);\n ctx"
        self.assertTrue(risk.undoes(reword, summed))

    def test_a_revert_of_last_weeks_change_names_its_pull_request(self):
        now = time.time()
        with tempfile.TemporaryDirectory() as repo:
            self.git(repo, "init", "-q")
            path = os.path.join(repo, "App.tsx")
            open(path, "w").write("one\ntwo\nthree\n")
            self.git(repo, "add", ".")
            self.git(repo, "commit", "-qm", "feat: old work (#100)", when=now - 30 * 86400)
            open(path, "w").write("one\ntwo\nfix from yesterday\nthree\n")
            self.git(repo, "commit", "-qam", "perf: avoid duplicate loads (#21369)", when=now - 86400)
            base = self.git(repo, "rev-parse", "HEAD").strip()
            stale = {"filename": "App.tsx", "status": "modified",
                     "patch": "@@ -1,4 +1,3 @@\n one\n two\n-fix from yesterday\n three"}
            self.assertEqual(risk.recent_reverts([stale], repo, base, own=21194, now=now), {21369: ["App.tsx"]})
            # Deleting only month-old lines, or the pull request's own lines, is not flagged.
            old = {"filename": "App.tsx", "status": "modified", "patch": "@@ -1,4 +1,3 @@\n-one\n two"}
            self.assertEqual(risk.recent_reverts([old], repo, base, own=21194, now=now), {})
            self.assertEqual(risk.recent_reverts([stale], repo, base, own=21369, now=now), {})
            # Out of time: nothing is checked, and the file is reported as unread rather than clear.
            unread = []
            self.assertEqual(risk.recent_reverts([stale], repo, base, own=21194, now=now, unread=unread, budget=0), {})
            self.assertEqual(unread, ["App.tsx"])


    def test_a_registry_split_into_one_file_per_entry_takes_nothing_back(self):
        # cmux#56291 (2026-11-25) moved agent-policy.json into agent-policy/<key>.json: its deleted lines live on in
        # the new files, and the check named 56 pull requests as taken back.
        now = time.time()
        with tempfile.TemporaryDirectory() as repo:
            self.git(repo, "init", "-q")
            path = os.path.join(repo, "policy.json")
            open(path, "w").write('"a": 1\n')
            self.git(repo, "add", ".")
            self.git(repo, "commit", "-qm", "feat: old (#100)", when=now - 30 * 86400)
            open(path, "w").write('"a": 1\n"b": 2\n')
            self.git(repo, "commit", "-qam", "feat: add b (#200)", when=now - 86400)
            base = self.git(repo, "rev-parse", "HEAD").strip()
            removed = {"filename": "policy.json", "status": "removed",
                       "patch": '@@ -1,2 +0,0 @@\n-"a": 1\n-"b": 2'}
            split = [removed, {"filename": "policy/a.json", "status": "added", "patch": "@@ -0,0 +1 @@\n+{}"},
                     {"filename": "policy/b.json", "status": "added", "patch": "@@ -0,0 +1 @@\n+{}"}]
            self.assertEqual(risk.recent_reverts(split, repo, base, own=300, now=now), {})
            catalog = [dict(removed, filename="policy.json"), {"filename": "policy.json.d/b.json", "status": "added"}]
            self.assertEqual(risk.recent_reverts(catalog, repo, base, own=300, now=now), {})
            # Deleting it with no directory in its place still takes #200's line back.
            self.assertEqual(risk.recent_reverts([removed], repo, base, own=300, now=now), {200: ["policy.json"]})


class MergeBaseTests(unittest.TestCase):
    """The merge base comes from git when the base history has both ends, not a `compare` call."""

    def test_the_merge_base_comes_from_git_and_falls_back_to_compare(self):
        env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t",
                   GIT_COMMITTER_EMAIL="t@t")

        def git(repo, *args):
            return subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True, text=True,
                                  env=env).stdout.strip()
        compared = []

        def fake_json(*args):
            compared.append(args[1])
            return {"sha": "c" * 40}
        saved = risk.gh_json
        risk.gh_json = fake_json
        try:
            with tempfile.TemporaryDirectory() as repo:
                git(repo, "init", "-q")
                git(repo, "commit", "-q", "--allow-empty", "-m", "fork")
                fork = git(repo, "rev-parse", "HEAD")
                git(repo, "commit", "-q", "--allow-empty", "-m", "base")
                base = git(repo, "rev-parse", "HEAD")
                git(repo, "checkout", "-q", "-b", "pr", fork)
                git(repo, "commit", "-q", "--allow-empty", "-m", "head")
                head = git(repo, "rev-parse", "HEAD")
                pr = {"base": {"sha": base}, "head": {"sha": head}}
                self.assertEqual(risk.merge_base_of("o/r", pr, repo), fork)
                self.assertEqual(compared, [])
                # The head was not fetched: compare answers.
                missing = {"base": {"sha": base}, "head": {"sha": HEAD}}
                self.assertEqual(risk.merge_base_of("o/r", missing, repo), "c" * 40)
                self.assertEqual(compared, [f"repos/o/r/compare/{base}...{HEAD}"])
        finally:
            risk.gh_json = saved


class GitEntriesTests(unittest.TestCase):
    """The changed files come from the base history's clone, not `pulls/N/files`: that read was the REST call whose
    budget refusals were risk evidence's false reds (7 of 22 cmux false reds in the 4 h to 2026-11-29 08Z)."""

    def git(self, repo, *args):
        env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t",
                   GIT_COMMITTER_EMAIL="t@t")
        return subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True, text=True,
                              env=env).stdout.strip()

    def fixture(self, repo):
        self.git(repo, "init", "-q")
        Path(repo, "keep.txt").write_text("one\ntwo\nthree\n")
        Path(repo, "gone.txt").write_text("bye\n")
        Path(repo, "old name.txt").write_text("".join(f"line {n}\n" for n in range(20)))
        self.git(repo, "add", "-A")
        self.git(repo, "commit", "-q", "-m", "fork")
        fork = self.git(repo, "rev-parse", "HEAD")
        Path(repo, "keep.txt").write_text("one\n2\nthree\n")
        Path(repo, "gone.txt").unlink()
        Path(repo, "new.txt").write_text("hi\n")
        self.git(repo, "mv", "old name.txt", "new name.txt")
        self.git(repo, "add", "-A")
        self.git(repo, "commit", "-q", "-m", "head")
        return fork, self.git(repo, "rev-parse", "HEAD")

    def test_git_lists_the_files_api_entries(self):
        with tempfile.TemporaryDirectory() as repo:
            fork, head = self.fixture(repo)
            got = {e["filename"]: e for e in risk.git_entries(repo, fork, head)}
        self.assertEqual(set(got), {"keep.txt", "gone.txt", "new.txt", "new name.txt"})
        self.assertEqual(got["keep.txt"]["status"], "modified")
        self.assertEqual(got["keep.txt"]["patch"], "@@ -1,3 +1,3 @@\n one\n-two\n+2\n three")
        self.assertEqual(got["gone.txt"]["status"], "removed")
        self.assertEqual(got["gone.txt"]["patch"], "@@ -1 +0,0 @@\n-bye")
        self.assertEqual(got["new.txt"]["status"], "added")
        self.assertEqual(got["new name.txt"]["status"], "renamed")
        self.assertEqual(got["new name.txt"]["previous_filename"], "old name.txt")
        self.assertEqual(got["new name.txt"]["patch"], "")
        self.assertEqual(risk.deleted_ranges(got["keep.txt"]["patch"]), [(2, 2)])

    def test_git_that_cannot_answer_whole_is_none(self):
        with tempfile.TemporaryDirectory() as repo:
            fork, _head = self.fixture(repo)
            self.assertIsNone(risk.git_entries(repo, fork, HEAD))
            self.assertIsNone(risk.git_entries(None, fork, fork))
            self.assertIsNone(risk.git_entries(repo, "main", fork))

    def test_a_modified_rename_in_a_blobless_clone_stays_a_rename(self):
        # Review F1 on cmux#67674: with the blobs missing, -M could not pair an inexact rename (a delete and an
        # add), the patch diff after the fetch did, the split did not line up and pr mode read the files API.
        with tempfile.TemporaryDirectory() as origin, tempfile.TemporaryDirectory() as parent:
            self.git(origin, "init", "-q")
            Path(origin, "a.txt").write_text("".join(f"line {n}\n" for n in range(40)))
            self.git(origin, "add", "-A")
            self.git(origin, "commit", "-q", "-m", "fork")
            fork = self.git(origin, "rev-parse", "HEAD")
            self.git(origin, "mv", "a.txt", "b.txt")
            Path(origin, "b.txt").write_text("".join(f"line {n}\n" for n in range(40)) + "one more\n")
            self.git(origin, "add", "-A")
            self.git(origin, "commit", "-q", "-m", "head")
            head = self.git(origin, "rev-parse", "HEAD")
            self.git(origin, "config", "uploadpack.allowFilter", "true")
            self.git(origin, "config", "uploadpack.allowAnySHA1InWant", "true")
            clone = str(Path(parent, "clone"))
            self.git(parent, "clone", "-q", "--filter=blob:none", "--no-checkout", f"file://{origin}", clone)
            blob = self.git(clone, "rev-parse", f"{head}:b.txt")
            lacks = subprocess.run(["git", "-C", clone, "cat-file", "-e", blob], capture_output=True,
                                   env=dict(os.environ, GIT_NO_LAZY_FETCH="1"))
            self.assertNotEqual(lacks.returncode, 0)  # the clone starts without the head's blob
            got = risk.git_entries(clone, fork, head)
        self.assertIsNotNone(got)
        self.assertEqual([(e["filename"], e["status"], e.get("previous_filename")) for e in got],
                         [("b.txt", "renamed", "a.txt")])
        self.assertIn("+one more", got[0]["patch"])

    def test_pr_mode_with_the_clone_makes_no_files_call(self):
        with tempfile.TemporaryDirectory() as repo, tempfile.TemporaryDirectory() as tmp:
            fork, head = self.fixture(repo)
            listed = []
            saved = risk.gh_json, risk.gh_items
            risk.gh_json = lambda *args: {"head": {"sha": head}, "base": {"sha": fork}, "body": "", "labels": [],
                                          "user": {"login": "a"}}
            risk.gh_items = lambda endpoint: listed.append(endpoint) or []
            try:
                out = Path(tmp) / "out"
                with contextlib.redirect_stdout(io.StringIO()):
                    risk.main(["pr", "--repo", "o/r", "--number", "7", "--github-output", str(out),
                               "--repo-dir", repo])
            finally:
                risk.gh_json, risk.gh_items = saved
            self.assertEqual([e for e in listed if "/files" in e], [])
            self.assertIn("tier=", out.read_text())


class RenderTests(unittest.TestCase):
    def test_a_file_name_cannot_start_a_workflow_command(self):
        name = "docs/a\n::add-mask::x`b.md"
        report = risk.render(risk.classify([name]), [])
        self.assertFalse(any(line.startswith("::") for line in report.splitlines()))
        self.assertIn("docs/a?::add-mask::x?b.md", report)
        self.assertEqual(risk.printable("a\u0085b\u2028c\u2029d"), "a?b?c?d")


class EvidenceTests(unittest.TestCase):
    def test_low_and_normal_never_wait_for_a_person(self):
        self.assertEqual(risk.missing_evidence("low"), [])
        self.assertEqual(risk.missing_evidence("normal", body=""), [])

    def test_high_is_held_only_by_a_block_on_the_head_and_warns_without_a_verdict(self):
        # No verdict yet: a warning, not a hold (the check passes and says so).
        self.assertEqual(risk.missing_evidence("high"), [])
        self.assertIn("no review verdict", risk.pending_review("high"))
        # A BLOCK or FIX that is the newest verdict on the head holds it.
        self.assertEqual(len(risk.missing_evidence("high", blocked=True)), 1)
        self.assertEqual(risk.pending_review("high", blocked=True), "")
        # A sign-off clears both; low and normal never warn.
        self.assertEqual(risk.missing_evidence("high", human_ok=True), [])
        self.assertEqual(risk.pending_review("high", human_ok=True), "")
        self.assertEqual(risk.pending_review("normal"), "")

    def test_the_evidence_command_fails_only_on_a_block(self):
        self.assertEqual(risk.main(["evidence", "--tier", "high"]), 0)
        self.assertEqual(risk.main(["evidence", "--tier", "high", "--blocked"]), 1)
        self.assertEqual(risk.main(["evidence", "--tier", "high", "--blocked", "--human-ok"]), 0)

    def test_a_takeback_holds_any_tier_until_the_description_owns_it(self):
        self.assertEqual(len(risk.missing_evidence("low", taken_back=[21369])), 1)
        body = "## Summary\nTakes back #21369: the olderLoadKey guard moved into the store\n"
        self.assertEqual(risk.missing_evidence("normal", body=body, taken_back=[21369]), [])
        # Owning one takeback doesn't clear another; a template comment doesn't count.
        self.assertEqual(len(risk.missing_evidence("normal", body=body, taken_back=[21369, 21384])), 1)
        self.assertEqual(len(risk.missing_evidence("normal", body="<!-- Takes back #21369: x -->",
                                                   taken_back=[21369])), 1)
        self.assertEqual(len(risk.missing_evidence("normal", body="Takes back #21369:", taken_back=[21369])), 1)

    def test_only_an_unowned_takeback_is_what_keeps_the_check_red(self):
        # risk-tier.yml fails the check on `takes_back`; a BLOCK alone only warns there.
        body = "Takes back #21369: the olderLoadKey guard moved into the store\n"
        self.assertEqual(risk.unowned_takebacks(body, [21369, 21384, 21384]), [21384])
        self.assertEqual(risk.unowned_takebacks(body, [21369]), [])
        self.assertEqual(risk.unowned_takebacks("", None), [])
        self.assertTrue(risk.missing_evidence("high", blocked=True))
        self.assertEqual(risk.unowned_takebacks("", []), [])

    def test_a_held_takeback_names_the_line_to_paste_in_its_error(self):
        """cmux#41154, a revert of #41113: land-judge quoted only the check's error annotation, which said "the job
        summary says how", so the revert sat refused until someone opened the summary. The annotation now carries the
        line itself, its PR number filled in."""
        self.assertEqual(risk.takeback_fix([41113]), "If the base is stale, merge it and push; if it's on purpose, "
                                                     "add a line `Takes back #41113: <why>`")
        self.assertIn("`Takes back #1: <why>` and `Takes back #2: <why>`", risk.takeback_fix([1, 2]))

        def run(body):
            saved = risk.gh_json, risk.gh_items, risk.recent_reverts, risk.merge_base_of
            risk.gh_json = lambda *args: {"head": {"sha": HEAD}, "base": {"sha": "c" * 40}, "body": body,
                                          "labels": [], "user": {"login": "a"}}
            risk.gh_items = lambda endpoint: ([{"filename": "scripts/ci/base_red_excuse.py", "patch": "@@ -1 +1 @@\n-a\n+b"}]
                                              if "/files" in endpoint else [])
            risk.recent_reverts = lambda *args, **kwargs: {41113: ["scripts/ci/base_red_excuse.py"]}
            risk.merge_base_of = lambda *args: "c" * 40
            try:
                with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()):
                    out = Path(tmp) / "out"
                    risk.main(["pr", "--repo", "o/r", "--number", "41154", "--github-output", str(out),
                               "--repo-dir", tmp])
                    return out.read_text()
            finally:
                risk.gh_json, risk.gh_items, risk.recent_reverts, risk.merge_base_of = saved
        out = run("Reverts #41113.")
        self.assertIn("takes_back=true", out)
        self.assertIn("takes_back_fix=If the base is stale, merge it and push; if it's on purpose, add a line "
                      "`Takes back #41113: <why>`\n", out)
        out = run("Takes back #41113: its rule reached base before its purpose split")
        self.assertIn("takes_back=false", out)
        self.assertIn("takes_back_fix=\n", out)

    def test_the_last_labeler_counts_and_a_removal_clears_it(self):
        added = {"event": "labeled", "label": {"name": "risk:human-ok"}, "actor": {"login": "leo"}}
        removed = {"event": "unlabeled", "label": {"name": "risk:human-ok"}, "actor": {"login": "leo"}}
        self.assertEqual(risk.last_labeler([added], "risk:human-ok"), "leo")
        self.assertIsNone(risk.last_labeler([added, removed], "risk:human-ok"))

    def test_only_a_person_other_than_the_author_approving_the_head_counts(self):
        def review(login, state="APPROVED", sha=HEAD, kind="User", assoc="MEMBER", at="2026-10-21T20:00:00Z"):
            return {"user": {"login": login, "type": kind}, "state": state, "commit_id": sha,
                    "author_association": assoc, "submitted_at": at, "body": ""}

        def signed(*reviews):
            return risk.signed_off([], list(reviews), HEAD, "teamleaderleo")
        self.assertEqual(signed(review("lawrencecchen")), "@lawrencecchen")
        self.assertIsNone(signed(review("teamleaderleo")))
        self.assertIsNone(signed(review("lawrencecchen", sha="f" * 40)))
        self.assertIsNone(signed(review("coderabbitai[bot]", kind="Bot")))
        self.assertIsNone(signed(review("drive-by", assoc="NONE")))
        # A later request for changes withdraws the approval; a comment doesn't.
        self.assertIsNone(signed(review("lawrencecchen"),
                                 review("lawrencecchen", "CHANGES_REQUESTED", at="2026-10-21T20:05:00Z")))
        self.assertEqual(signed(review("lawrencecchen"),
                                review("lawrencecchen", "COMMENTED", at="2026-10-21T20:05:00Z")), "@lawrencecchen")


class ShipReceiptTests(unittest.TestCase):
    # The receipts here come from another account than the pull request's author (teamleaderleo): the rule
    # from before Author-agent. SameAccountReceiptTests covers a receipt from the author's own account.
    def comment(self, body, at="2026-10-21T20:00:00Z", association="MEMBER", kind="User"):
        return {"body": body, "created_at": at, "author_association": association,
                "user": {"login": "lawrencecchen", "type": kind}}

    @staticmethod
    def signed(comments, reviews, head=HEAD, author="teamleaderleo"):
        return risk.signed_off(comments, reviews, head, author)

    def review(self, body="", state="COMMENTED", at="2026-10-21T20:00:00Z", login="lawrencecchen"):
        return {"body": body, "state": state, "commit_id": HEAD, "submitted_at": at,
                "author_association": "MEMBER", "user": {"login": login, "type": "User"}}

    def test_an_independent_ship_at_the_full_head_signs_off(self):
        comments = [self.comment(f"Review (subagent, correctness first): SHIP at {HEAD}\n\ndetails")]
        self.assertEqual(self.signed(comments, [], HEAD), "review (subagent, correctness first)")

    def test_a_short_sha_or_another_head_does_not(self):
        for line in (f"Review (subagent): SHIP at {HEAD[:12]}", "Review (subagent): SHIP at " + "f" * 40,
                     f"Addressed review: nothing blocking at {HEAD}"):
            self.assertIsNone(self.signed([self.comment(line)], [], HEAD), line)
        # A self-review is a review like any other (Leo, 2026-11-14: "this is no longer a requirement").
        self.assertEqual(self.signed([self.comment(f"Review (self): SHIP at {HEAD}")], [], HEAD), "review (self)")

    def test_the_receipt_must_lead_the_comment(self):
        self.assertIsNone(self.signed([self.comment(f"Notes\nReview (subagent): SHIP at {HEAD}")], [], HEAD))

    def test_a_newer_block_beats_an_earlier_ship(self):
        comments = [self.comment(f"Review (subagent): SHIP at {HEAD}", at="2026-10-21T20:00:00Z"),
                    self.comment(f"Review (codex): BLOCK at {HEAD}: races", at="2026-10-21T20:05:00Z")]
        self.assertIsNone(self.signed(comments, [], HEAD))
        comments.append(self.comment(f"Review (codex): SHIP at {HEAD}", at="2026-10-21T20:10:00Z"))
        self.assertEqual(self.signed(comments, [], HEAD), "review (codex)")

    def test_a_block_in_a_review_body_or_a_change_request_beats_an_earlier_ship(self):
        ship = [self.comment(f"Review (subagent): SHIP at {HEAD}", at="2026-10-21T20:00:00Z")]
        later = "2026-10-21T20:05:00Z"
        self.assertIsNone(self.signed(ship, [self.review(f"Review (codex): BLOCK at {HEAD}", at=later)], HEAD))
        self.assertIsNone(self.signed(ship, [self.review(state="CHANGES_REQUESTED", at=later)], HEAD))
        self.assertEqual(self.signed(ship, [self.review(f"Review (codex): SHIP at {HEAD}", at=later)], HEAD),
                         "review (codex)")

    def test_a_newer_block_comment_beats_an_approval(self):
        approval = [self.review(state="APPROVED", at="2026-10-21T20:00:00Z")]
        block = [self.comment(f"Review (subagent): BLOCK at {HEAD}", at="2026-10-21T20:05:00Z")]
        self.assertIsNone(self.signed(block, approval, HEAD, "teamleaderleo"))

    def test_a_block_wins_a_tie(self):
        comments = [self.comment(f"Review (codex): BLOCK at {HEAD}"), self.comment(f"Review (subagent): SHIP at {HEAD}")]
        self.assertIsNone(self.signed(comments, [], HEAD))

    def test_bots_and_outside_accounts_do_not_count(self):
        line = f"Review (subagent): SHIP at {HEAD}"
        self.assertIsNone(self.signed([self.comment(line, kind="Bot")], [], HEAD))
        self.assertIsNone(self.signed([self.comment(line, association="CONTRIBUTOR")], [], HEAD))


class PrivateMemberReceiptTests(unittest.TestCase):
    """PR #38436 (2026-11-08): `risk evidence` said "no review verdict on the head commit yet" after a valid
    `Review (claude-17-review-w3h, started by claude-17): SHIP at <head>` comment, while the same classifier run
    on a person's token signed it off. The poster, lawrencecchen, is a private member of the organization.
    A person's token reads that comment's author_association as MEMBER; the workflow's GITHUB_TOKEN and App
    token cannot see a private membership and read CONTRIBUTOR, so the receipt was not trusted. A login whose
    association is not trusted now counts when its permission on the repository is write or higher."""

    BODY = "Author-agent: claude-opus-5-5 (W3-H)"
    LINE = f"Review (claude-17-review-w3h, started by claude-17): SHIP at {HEAD}"

    def comment(self, association="CONTRIBUTOR", login="lawrencecchen"):
        return {"body": self.LINE, "created_at": "2026-11-08T20:08:13Z", "author_association": association,
                "user": {"login": login, "type": "User"}}

    def pull(self):
        return {"body": self.BODY, "author_association": "CONTRIBUTOR", "head": {"sha": HEAD},
                "user": {"login": "lawrencecchen", "type": "User"}, "labels": []}

    def test_a_write_role_counts_whatever_the_token_reads_as_association(self):
        roles = {"lawrencecchen": "admin", "drive-by": "read"}
        signed = risk.signed_off([self.comment()], [], HEAD, "lawrencecchen", self.pull(), permission=roles.get)
        self.assertEqual(signed, "review (claude-17-review-w3h, started by claude-17)")
        self.assertIsNone(risk.signed_off([self.comment(login="drive-by")], [], HEAD, "lawrencecchen", self.pull(),
                                          permission=roles.get))
        # Without a permission reader the association alone decides, as before.
        self.assertIsNone(risk.signed_off([self.comment()], [], HEAD, "lawrencecchen", self.pull()))

    def test_human_ok_by_reads_the_permission_of_an_untrusted_association(self):
        asked = []

        def fake_json(*args):
            asked.append(args[-1])
            if args[-1].endswith("/collaborators/lawrencecchen/permission"):
                return {"role_name": "admin"}
            raise AssertionError(f"unexpected read {args}")
        answers = {"repos/o/r/issues/7/comments?per_page=100": [self.comment(), self.comment()],
                   "repos/o/r/pulls/7/reviews?per_page=100": []}
        saved = risk.gh_items, risk.gh_json
        risk.gh_items, risk.gh_json = answers.__getitem__, fake_json
        try:
            who, blocked = risk.human_ok_by("o/r", "7", self.pull())
        finally:
            risk.gh_items, risk.gh_json = saved
        self.assertFalse(blocked)
        self.assertEqual(who, f"review (claude-17-review-w3h, started by claude-17) shipped {HEAD[:12]}")
        # One read per login, however many comments it posted.
        self.assertEqual(asked, ["repos/o/r/collaborators/lawrencecchen/permission"])


class SameAccountReceiptTests(unittest.TestCase):
    """A SHIP from the pull request author's own account counts from any reviewer: any model family, any starter,
    the pull request's own agent included. Leo, 2026-11-14, on the review rule "need a review from a model family
    other than": "this is no longer a requirement". Before, the cmux-ad m25 item 7 rule (#36311, #36941) refused a
    same-account SHIP unless it named `<reviewer agent id>, started by <agent id>`, neither the description's
    `Author-agent:` or `Agent session:` aid. A BLOCK at the head still holds it."""

    AUTHOR = "lawrencecchen"

    def pr(self, body="Author-agent: claude-author\n\n## Summary\nx"):
        return {"body": body, "author_association": "MEMBER", "head": {"sha": HEAD},
                "user": {"login": self.AUTHOR, "type": "User"}, "labels": []}

    def comment(self, body, login=AUTHOR, at="2026-10-21T20:00:00Z"):
        return {"body": body, "created_at": at, "author_association": "MEMBER",
                "user": {"login": login, "type": "User"}}

    def signed(self, *comments, body="Author-agent: claude-author\n\n## Summary\nx"):
        return risk.signed_off(list(comments), [], HEAD, self.AUTHOR, self.pr(body))

    def test_a_ship_from_the_pull_requests_own_agent_counts(self):
        # Each shape the old rule refused: the author agent as reviewer, a reviewer it started (any case or markup),
        # the #36311 shape with no starter, and the #38430 shape where the author lane started router-review.
        for line in (f"Review (claude-author, started by lead): SHIP at {HEAD}",
                     f"Review (claude-review-subagent): SHIP at {HEAD}",
                     f"Review (claude-review-subagent, started by claude-author): SHIP at {HEAD}",
                     f"Review (claude-review-subagent, started by Claude-Author): SHIP at {HEAD}",
                     f"Review (codex, router-review, started by claude-author): SHIP at {HEAD}",
                     f"Review (claude-opus-5-5, self-review): SHIP at {HEAD}"):
            label = line[len("Review ("):line.index("):")]
            self.assertEqual(self.signed(self.comment(line)), f"review ({label})", line)
            self.assertEqual(self.signed(self.comment(line), body="- **Author-agent:** `claude-author`\n"),
                             f"review ({label})", line)
            self.assertEqual(risk.refusal(risk.parse(line, HEAD), True, {"claude-author"}), None, line)

    def test_any_model_family_counts_with_or_without_an_author_agent_line(self):
        footer_author = "aid-98f665da0f19e1e599c6"
        footer = f"## Summary\nx\n\nAgent session: [agent session](https://cmux.com/deeplink/agent?id={footer_author})"
        for body in ("Author-agent: claude-author\n\n## Summary\nx", "## Summary\nx", footer,
                     "## Summary\nx\n<!-- Author-agent: claude-author -->"):
            for line in (f"Review (codex gpt-6-astra high, started by lead): SHIP at {HEAD}",
                         f"Review (claude-opus-5-5, started by claude-author): SHIP at {HEAD}",
                         f"Review (codex, router-review, started by {footer_author}): SHIP at {HEAD}"):
                self.assertIsNotNone(self.signed(self.comment(line), body=body), (body, line))
        # The same line in the description counts too.
        self.assertEqual(self.signed(body=f"Author-agent: claude-author\nReview (claude-author): SHIP at {HEAD}"),
                         "review (claude-author) in the description")

    def test_a_block_at_the_head_still_refuses(self):
        ship = self.comment(f"Review (claude-author): SHIP at {HEAD}", at="2026-10-21T20:00:00Z")
        other = self.comment(f"Review (codex): SHIP at {HEAD}", login="austinywang", at="2026-10-21T20:00:00Z")
        block = self.comment(f"Review (claude-review-subagent, started by claude-author): BLOCK at {HEAD}",
                             at="2026-10-21T20:05:00Z")
        self.assertIsNone(self.signed(ship, block))
        self.assertIsNone(self.signed(other, block, body="## Summary\nx"))
        # A BLOCK wins a tie, and a later own-agent SHIP clears it.
        self.assertIsNone(self.signed(dict(ship, created_at="2026-10-21T20:05:00Z"), block))
        later = self.comment(f"Review (claude-author): SHIP at {HEAD}", at="2026-10-21T20:10:00Z")
        self.assertEqual(self.signed(ship, block, later), "review (claude-author)")

    def test_the_agent_session_footer_still_names_the_author_agent(self):
        # #42066: author_agents() reads the footer's aid as well as Author-agent (for readers outside this gate).
        author = "aid-98f665da0f19e1e599c6"
        footer = f"## Summary\nx\n\nAgent session: [agent session](https://cmux.com/deeplink/agent?id={author})"
        session = "Agent session: [lane](https://cmux.com/deeplink/agent?harness=claude&session=616eb19f&host=lane-6)"
        self.assertEqual(risk.author_agents(session), set())
        self.assertEqual(risk.author_agents(f"Author-agent: Claude-Author\n{footer}"), {"claude-author", author})

    # The review service an author lane asks for (`router-review OWNER/REPO N --request`): next-review reviews the
    # head and the cmux-bot App posts its receipt, so the author neither starts the reviewer nor writes the line.
    def bot(self, body, at="2026-10-21T20:00:00Z", node_id="BOT_kgDOFMYsLQ", login="cmux-bot[bot]", kind="Bot"):
        return {"body": body, "created_at": at, "submitted_at": at, "author_association": "NONE", "commit_id": HEAD,
                "user": {"login": login, "type": kind, "node_id": node_id}}

    def test_the_review_service_receipt_counts_and_so_does_an_author_started_one(self):
        service = self.bot(f"Review (codex gpt-6.1-sol xhigh, next-review): SHIP at {HEAD}")
        self.assertEqual(self.signed(service), "review (codex gpt-6.1-sol xhigh, next-review)")
        # Posted as a review body too.
        self.assertEqual(risk.signed_off([], [dict(service, state="COMMENTED")], HEAD, self.AUTHOR, self.pr()),
                         "review (codex gpt-6.1-sol xhigh, next-review)")
        # The #38430 shape: the author lane started router-review itself; that counts too now.
        self.assertEqual(self.signed(
            self.comment(f"Review (codex, router-review, started by claude-author): SHIP at {HEAD}")),
            "review (codex, router-review, started by claude-author)")

    def test_only_the_cmux_bot_app_by_node_id_counts_and_never_its_approval(self):
        line = f"Review (codex gpt-6.1-sol xhigh, next-review): SHIP at {HEAD}"
        for item in (self.bot(line, node_id="BOT_wrong"), self.bot(line, login="other-bot[bot]"),
                     self.bot(line, kind="User")):
            self.assertIsNone(self.signed(item), item["user"])
        approval = dict(self.bot("cmux-bot approves it"), state="APPROVED")
        self.assertIsNone(risk.signed_off([], [approval], HEAD, self.AUTHOR, self.pr()))
        # An approval whose body mirrors a self-started receipt never counts, and never beats a BLOCK.
        mirrored = dict(self.bot(f"Review (codex, router-review, started by claude-author): SHIP at {HEAD}",
                                 at="2026-10-21T20:10:00Z"), state="APPROVED")
        self.assertIsNone(risk.signed_off([], [mirrored], HEAD, self.AUTHOR, self.pr()))
        block = self.comment(f"Review (codex-reviewer-7, started by lead): BLOCK at {HEAD}")
        self.assertIsNone(risk.signed_off([block], [mirrored], HEAD, self.AUTHOR, self.pr()))

    def test_a_later_service_block_beats_an_earlier_ship(self):
        ship = self.comment(f"Review (codex-reviewer-7, started by lead): SHIP at {HEAD}", at="2026-10-21T20:00:00Z")
        block = self.bot(f"Review (codex gpt-6.1-sol xhigh, next-review): BLOCK at {HEAD}", at="2026-10-21T20:05:00Z")
        self.assertIsNone(self.signed(ship, block))

    def test_a_receipt_counts_from_another_account_and_from_the_authors_own(self):
        line = f"Review (claude-review-subagent): SHIP at {HEAD}"
        self.assertEqual(self.signed(self.comment(line, login="austinywang")), "review (claude-review-subagent)")
        self.assertEqual(self.signed(self.comment(line, login="austinywang"), body="no agent line"),
                         "review (claude-review-subagent)")
        self.assertEqual(self.signed(self.comment(line)), "review (claude-review-subagent)")


class DescriptionVerdictTests(unittest.TestCase):
    """A review verdict in the PR description, so a review needs no receipt comment. The description is the
    author's own account, so its SHIP lines name the reviewer agent and who started it, and the description
    names its Author-agent (risk_tier.py)."""

    def pr(self, body, association="MEMBER", kind="User"):
        body = f"Author-agent: claude-author\n{body}"
        return {"body": body, "author_association": association, "head": {"sha": HEAD},
                "user": {"login": "teamleaderleo", "type": kind}, "labels": []}

    def comment(self, body, at="2026-10-21T20:00:00Z"):
        return {"body": body, "created_at": at, "author_association": "MEMBER",
                "user": {"login": "teamleaderleo", "type": "User"}}

    def state(self, body, comments=(), **pr):
        """(signed off, blocked, warning) as pr_mode grades a high pull request, without the API."""
        pull = self.pr(body, **pr)
        found = risk.head_verdicts(list(comments), [], HEAD, "teamleaderleo", pull)
        who = risk.signed_off(list(comments), [], HEAD, "teamleaderleo", pull) if found else None
        blocked = bool(found) and who is None
        return who, blocked, risk.missing_evidence("high", who is not None, body, blocked=blocked), \
            risk.pending_review("high", who is not None, blocked)

    def test_a_ship_line_at_the_head_in_the_description_signs_off(self):
        body = f"## Summary\nFixes the gate.\n\nReview (codex gpt-6-astra xhigh, started by lead): SHIP at {HEAD}\n"
        who, blocked, missing, pending = self.state(body)
        self.assertEqual(who, "review (codex gpt-6-astra xhigh, started by lead) in the description")
        self.assertEqual((blocked, missing, pending), (False, [], ""))
        # A list item or quote around it still counts.
        self.assertIsNotNone(self.state(f"- Review (codex, started by lead): SHIP at {HEAD}")[0])

    def test_a_ship_at_an_older_head_is_no_verdict_and_only_warns(self):
        who, blocked, missing, pending = self.state("Review (codex): SHIP at " + "f" * 40)
        self.assertEqual((who, blocked, missing), (None, False, []))
        self.assertIn("no review verdict", pending)
        # Nor does a short sha or a line inside an HTML comment.
        for body in (f"Review (codex): SHIP at {HEAD[:12]}", f"<!--\nReview (codex): SHIP at {HEAD}\n-->"):
            self.assertEqual(self.state(body)[:3], (None, False, []), body)
        # A self-review in the description counts (Leo, 2026-11-14: "this is no longer a requirement").
        self.assertEqual(self.state(f"Review (self): SHIP at {HEAD}")[0], "review (self) in the description")

    def test_a_fix_or_block_at_the_head_holds(self):
        for word in ("FIX", "BLOCK"):
            who, blocked, missing, pending = self.state(f"Review (codex): {word} at {HEAD}: races")
            self.assertEqual((who, blocked, pending), (None, True, ""), word)
            self.assertEqual(len(missing), 1, word)
        # A FIX and a SHIP in the same description: the block wins the tie.
        self.assertTrue(self.state(f"Review (a): SHIP at {HEAD}\nReview (b): FIX at {HEAD}")[1])

    def test_no_verdict_only_warns(self):
        self.assertEqual(self.state("## Summary\nNothing about a review here.")[:3], (None, False, []))

    def test_a_comment_ship_still_signs_off_and_a_later_comment_block_beats_the_description(self):
        ship = self.comment(f"Review (subagent, started by lead): SHIP at {HEAD}")
        self.assertEqual(self.state("no verdict here", [ship])[0], "review (subagent, started by lead)")
        block = self.comment(f"Review (codex): BLOCK at {HEAD}: races")
        self.assertTrue(self.state(f"Review (codex, started by lead): SHIP at {HEAD}", [block])[1])
        # And a comment SHIP clears a FIX line left in the description.
        self.assertEqual(self.state(f"Review (codex): FIX at {HEAD}", [ship])[0], "review (subagent, started by lead)")

    def test_the_description_author_is_trusted_like_a_commenter(self):
        line = f"Review (codex): SHIP at {HEAD}"
        self.assertIsNone(self.state(line, association="CONTRIBUTOR")[0])
        self.assertIsNone(self.state(line, association="NONE")[0])
        self.assertIsNone(self.state(line, kind="Bot")[0])

    def grade_end_to_end(self, body, comments=()):
        """pr_mode with the API stubbed: (GITHUB_OUTPUT text, summary). `comments=None` makes the comments read fail."""
        pull = dict(self.pr(body), base={"sha": "b" * 40})
        answers = {
            "repos/o/r/pulls/7/files?per_page=100": [{"filename": "scripts/ci/risk_tier.py", "patch": ""}],
            "repos/o/r/issues/7/comments?per_page=100": None if comments is None else list(comments),
            "repos/o/r/pulls/7/reviews?per_page=100": [],
            "repos/o/r/issues/7/events?per_page=100": [],
        }
        saved = risk.gh_items, risk.gh_json

        def items(endpoint):
            if answers[endpoint] is None:
                raise subprocess.CalledProcessError(1, ["gh", "api", endpoint])
            return answers[endpoint]
        risk.gh_items = items
        risk.gh_json = lambda *args: pull
        try:
            with tempfile.TemporaryDirectory() as tmp:
                out, summary = Path(tmp) / "out", Path(tmp) / "summary"
                risk.main(["pr", "--repo", "o/r", "--number", "7", "--github-output", str(out),
                           "--summary", str(summary)])
                return out.read_text(), summary.read_text()
        finally:
            risk.gh_items, risk.gh_json = saved

    def test_the_grade_passes_with_a_warning_and_holds_on_a_block(self):
        """pr_mode end to end with the API stubbed: ready is false only for a BLOCK or FIX on the head."""
        grade = self.grade_end_to_end
        out, summary = grade(f"Review (codex, started by lead): SHIP at {HEAD}")
        self.assertIn("tier=high", out)
        self.assertIn("ready=true", out)
        self.assertIn("Signed off: review (codex, started by lead) in the description shipped", summary)
        out, summary = grade("no verdict")
        self.assertIn("ready=true", out)
        self.assertIn("Warning: no review verdict", summary)
        out, summary = grade(f"Review (codex): FIX at {HEAD}")
        self.assertIn("ready=false", out)
        out, _ = grade("no verdict", [self.comment(f"Review (subagent, started by lead): SHIP at {HEAD}")])
        self.assertIn("ready=true", out)
        # An unreadable comment read could hide a BLOCK: it holds, and never only warns.
        out, summary = grade("no verdict", None)
        self.assertIn("ready=false", out)
        self.assertIn("could not be read", summary)
        self.assertNotIn("Warning:", summary)

    def test_only_a_refused_sign_off_read_asks_for_a_second_grade(self):
        """risk-tier.yml grades on the glaeda-route App's read and grades again on GITHUB_TOKEN only when this says
        the sign-off read was refused. It used to grade every held pull request twice: a FIX on the head, read
        fine, spent about ten more GITHUB_TOKEN calls (files, comments, reviews, label events) on the
        self-hosted runners' token hour, the one the production promote gates read (2026-11-21)."""
        out, _ = self.grade_end_to_end(f"Review (codex): FIX at {HEAD}")
        self.assertIn("ready=false", out)
        self.assertIn("signoff_unread=false", out.splitlines())
        out, _ = self.grade_end_to_end(f"Review (codex, started by lead): SHIP at {HEAD}")
        self.assertIn("signoff_unread=false", out.splitlines())
        out, _ = self.grade_end_to_end("no verdict", None)
        self.assertIn("ready=false", out)
        self.assertIn("signoff_unread=true", out.splitlines())


class StandaloneCheckoutTests(unittest.TestCase):
    """risk-tier.yml runs from main and checks out only scripts/ci/risk_tier.py from the base, so the script must
    run with no other file beside it. #36941 moved the receipt grammar into its own module and every `risk evidence`
    run failed with "ModuleNotFoundError: No module named 'receipt_grammar'"."""

    def test_risk_tier_runs_from_a_directory_holding_only_that_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            alone = Path(tmp) / "scripts" / "ci"
            alone.mkdir(parents=True)
            (alone / "risk_tier.py").write_text((ROOT / "scripts/ci/risk_tier.py").read_text(encoding="utf-8"),
                                                encoding="utf-8")
            files = Path(tmp) / "files.txt"
            files.write_text("scripts/ci/risk_tier.py\n", encoding="utf-8")
            result = subprocess.run([sys.executable, "-I", str(alone / "risk_tier.py"), "classify", "--files", str(files)],
                                    cwd=tmp, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("high", result.stdout)


class EventPayloadTests(unittest.TestCase):
    """pr_mode reads the pull request from the event payload, so a run makes no GET pulls/N call."""

    def run_pr(self, event, attempt="1"):
        calls = []
        saved_attempt = os.environ.get("GITHUB_RUN_ATTEMPT")
        os.environ["GITHUB_RUN_ATTEMPT"] = attempt
        self.addCleanup(lambda: os.environ.pop("GITHUB_RUN_ATTEMPT", None) if saved_attempt is None
                        else os.environ.__setitem__("GITHUB_RUN_ATTEMPT", saved_attempt))

        def fake_json(*args):
            calls.append(args[1])
            return {"head": {"sha": HEAD}, "base": {"sha": "c" * 40}, "body": "from the API"}

        saved = risk.gh_json, risk.gh_items
        risk.gh_json, risk.gh_items = fake_json, lambda endpoint: [{"filename": "docs/a.md", "patch": ""}]
        try:
            with tempfile.TemporaryDirectory() as tmp:
                out, payload = Path(tmp) / "out", Path(tmp) / "event.json"
                args = ["pr", "--repo", "o/r", "--number", "7", "--github-output", str(out)]
                if event is not None:
                    payload.write_text(event)
                    args += ["--event", str(payload)]
                with contextlib.redirect_stdout(io.StringIO()):
                    risk.main(args)
                return calls, out.read_text()
        finally:
            risk.gh_json, risk.gh_items = saved

    def test_the_event_s_pull_request_replaces_the_pulls_call(self):
        event = json.dumps({"pull_request": {"number": 7, "head": {"sha": HEAD}, "base": {"sha": "c" * 40},
                                             "body": "", "labels": [], "user": {"login": "a"}}})
        calls, out = self.run_pr(event)
        self.assertEqual(calls, [])
        self.assertIn("tier=low", out)

    def test_a_re_run_reads_the_pull_request_live(self):
        """A re-run gets the first attempt's frozen payload: it must grade today's pull request."""
        event = json.dumps({"pull_request": {"number": 7, "head": {"sha": HEAD}, "base": {"sha": "c" * 40}}})
        calls, _ = self.run_pr(event, attempt="2")
        self.assertEqual(calls, ["repos/o/r/pulls/7"])

    def test_no_payload_another_pull_request_or_a_broken_file_reads_the_api(self):
        other = json.dumps({"pull_request": {"number": 8, "head": {"sha": HEAD}, "base": {"sha": "c" * 40}}})
        no_head = json.dumps({"pull_request": {"number": 7, "base": {"sha": "c" * 40}}})
        for event in (None, other, no_head, "not json", json.dumps({"issue": {}})):
            calls, out = self.run_pr(event)
            self.assertEqual(calls, ["repos/o/r/pulls/7"], event)
            self.assertIn("tier=low", out)


class mock_sleep(contextlib.ContextDecorator):
    """time.sleep as a no-op inside the block."""
    def __enter__(self):
        self.saved = risk.time.sleep
        risk.time.sleep = lambda s: None
    def __exit__(self, *exc):
        risk.time.sleep = self.saved


class RateLimitedPrModeTests(unittest.TestCase):
    def test_quota_failure_is_red_ungraded_and_not_ready(self):
        error = risk.RateLimited(1, ["gh", "api", "repos/o/r/pulls/7/files"],
                                 endpoint="repos/o/r/pulls/7/files", status=403, reset=2000000000,
                                 stderr="provider refused")
        saved = risk.gh_items
        def limited(endpoint):
            raise error
        risk.gh_items = limited
        self.addCleanup(lambda: setattr(risk, "gh_items", saved))
        with tempfile.TemporaryDirectory() as tmp:
            out, summary = Path(tmp) / "out", Path(tmp) / "summary"
            stdout = io.StringIO()
            with contextlib.redirect_stdout(stdout):
                code = risk.main(["pr", "--repo", "o/r", "--number", "7", "--github-output", str(out),
                                  "--summary", str(summary)])
            self.assertEqual(code, 1)
            self.assertIn("ready=false\n", out.read_text())
            self.assertIn("tier=ungraded\n", out.read_text())
            self.assertNotIn("takes_back=", out.read_text())
            self.assertIn("not a verdict", summary.read_text())
            self.assertNotIn("provider refused", summary.read_text())
            markers = [line for line in stdout.getvalue().splitlines()
                       if line.startswith("risk-evidence.rate-limited ")]
            self.assertEqual(len(markers), 1)
            self.assertEqual(json.loads(markers[0].split(" ", 1)[1]), error.marker)

    def test_known_unowned_takeback_survives_later_quota_refusal(self):
        pull = {"body": "", "head": {"sha": HEAD}, "base": {"sha": "b" * 40}}
        error = risk.RateLimited(1, ["gh", "api", "repos/o/r/pulls/7/reviews"],
                                 endpoint="repos/o/r/pulls/7/reviews", status=429, reset=2000000000)
        with tempfile.TemporaryDirectory() as tmp:
            out, summary = Path(tmp) / "out", Path(tmp) / "summary"
            stdout = io.StringIO()
            with mock.patch.object(risk, "gh_items", return_value=[{"filename": "scripts/ci/risk_tier.py", "patch": ""}]), \
                    mock.patch.object(risk, "gh_json", return_value=pull), \
                    mock.patch.object(risk, "merge_base_of", return_value="b" * 40), \
                    mock.patch.object(risk, "recent_reverts", return_value={57000: ["docs/note.md"]}), \
                    mock.patch.object(risk, "human_ok_by", side_effect=error), contextlib.redirect_stdout(stdout):
                code = risk.main(["pr", "--repo", "o/r", "--number", "7", "--repo-dir", tmp,
                                  "--github-output", str(out), "--summary", str(summary)])
            self.assertEqual(code, 1)
            self.assertEqual(error.takeback_numbers, [57000])
            self.assertIn("Takes back #57000:", stdout.getvalue())
            self.assertIn("Takes back #57000:", summary.read_text())
            self.assertNotIn("takes_back=false", out.read_text())



class GhFailureTests(unittest.TestCase):
    def setUp(self):
        self.saved_run, self.saved_sleep, self.saved_time = subprocess.run, time.sleep, time.time
        self.saved_waited = risk._rate_waited
        self.addCleanup(self.restore)
        risk._rate_waited = 0
        risk.time.time = lambda: 1000
        self.calls, self.slept = [], []
        risk.time.sleep = self.slept.append

    def restore(self):
        risk.subprocess.run, risk.time.sleep, risk.time.time = self.saved_run, self.saved_sleep, self.saved_time
        risk._rate_waited = self.saved_waited

    def response(self, status, headers, body="{}", code=1, stderr="quota words are not evidence"):
        def run(args, **kwargs):
            self.calls.append(args)
            return subprocess.CompletedProcess(args, code, stdout=f"HTTP/2.0 {status} X\r\n" +
                "\r\n".join(f"{k}: {v}" for k, v in headers.items()) + "\r\n\r\n" + body, stderr=stderr)
        risk.subprocess.run = run

    def call(self):
        with contextlib.redirect_stderr(io.StringIO()):
            return risk.gh_run(["gh", "api", "repos/o/r/pulls/7/files"])

    def test_primary_limit_far_from_reset_stops_without_retry(self):
        self.response(403, {"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "2800"})
        with self.assertRaises(risk.RateLimited) as caught:
            self.call()
        self.assertEqual(caught.exception.marker, dict(endpoint="repos/o/r/pulls/7/files", status=403,
                                                       reset=2800, graded=False))
        self.assertEqual(len(self.calls), 1)
        self.assertEqual(self.slept, [])
        self.assertIn("--include", self.calls[0])

    def test_near_reset_waits_once_and_job_budget_includes_padding(self):
        self.response(403, {"x-ratelimit-remaining": "0", "x-ratelimit-reset": "1050"})
        with self.assertRaises(risk.RateLimited):
            self.call()
        self.assertEqual((len(self.calls), self.slept), (2, [51]))
        self.calls.clear(); self.slept.clear()
        with self.assertRaises(risk.RateLimited):
            self.call()
        self.assertEqual((len(self.calls), self.slept), (1, []))

    def test_retry_after_takes_precedence_on_403_and_429(self):
        for status in (403, 429):
            with self.subTest(status=status):
                self.response(status, {"Retry-After": "3600", "X-RateLimit-Reset": "1001"})
                with self.assertRaises(risk.RateLimited) as caught:
                    self.call()
                self.assertEqual(caught.exception.marker["reset"], 4600)
        self.assertEqual(self.slept, [])

    def test_only_structured_quota_is_classified(self):
        for status, headers in ((403, {}), (429, {}), (404, {"Retry-After": "60"}),
                                (503, {"x-ratelimit-remaining": "0"})):
            with self.subTest(status=status):
                self.response(status, headers, stderr="gh: API rate limit exceeded; secondary rate; abuse detection")
                with self.assertRaises(subprocess.CalledProcessError) as caught:
                    self.call()
                self.assertNotIsInstance(caught.exception, risk.RateLimited)

    def test_raw_and_json_success_strip_only_http_envelope(self):
        for body in ('[{"number": 7}]', 'fn main() {\n    // HTTP/2 403\n}\n'):
            self.response(200, {"Content-Type": "text/plain"}, body=body, code=0, stderr="")
            self.assertEqual(self.call(), body)
        self.assertEqual(self.slept, [])

    def test_endpoint_with_raw_header_option(self):
        self.assertEqual(risk.api_endpoint(["gh", "api", "-H", "Accept: raw", "repos/o/r/contents/a?ref=123"]),
                         "repos/o/r/contents/a?ref=123")

    def test_http_date_retry_after_is_a_reset_boundary(self):
        self.response(429, {"Retry-After": "Thu, 01 Jan 1970 01:00:00 GMT"})
        with self.assertRaises(risk.RateLimited) as caught:
            self.call()
        self.assertEqual(caught.exception.marker["reset"], 3600)
        self.assertEqual(self.slept, [])

    def test_bad_reset_uses_bounded_secondary_fallback(self):
        self.response(403, {"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "NaN",
                            "Retry-After": "not a date"})
        with self.assertRaises(risk.RateLimited) as caught:
            self.call()
        self.assertEqual(caught.exception.marker["reset"], 1060)
        self.assertEqual(self.slept, [61])

    def test_quota_diagnostic_contains_no_provider_controlled_text(self):
        self.response(403, {"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "2800"},
                      body="private response", stderr="##[warning]provider text")
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr), self.assertRaises(risk.RateLimited):
            risk.gh_run(["gh", "api", "repos/o/r/pulls/7/files"])
        self.assertIn("GitHub API quota: structured refusal", stderr.getvalue())
        self.assertNotIn("private response", stderr.getvalue())
        self.assertNotIn("provider text", stderr.getvalue())

    def test_http_looking_body_cannot_spoof_the_status(self):
        self.response(500, {}, body="HTTP/2 429 Too Many Requests\nretry-after: 60\n\n{}")
        with self.assertRaises(subprocess.CalledProcessError) as caught:
            self.call()
        self.assertNotIsInstance(caught.exception, risk.RateLimited)

    def test_optional_rust_source_read_propagates_quota(self):
        self.response(403, {"x-ratelimit-remaining": "0", "x-ratelimit-reset": "2800"})
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(risk.RateLimited):
            risk.rust_sources("o/r", "a" * 40, {"x": "a.rs"})



class RustSourcesFromGitTests(unittest.TestCase):
    """Rust sources come from risk-tier.yml's blobless history, not the contents API, when it has them: risk
    evidence went red on a refused REST budget (2026-11-28, ledger hq docs/findings/2026-11-28-rerun-green-ledger.md),
    and a contents read per Rust file spent that budget."""

    def git(self, repo, *args):
        env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t",
                   GIT_COMMITTER_EMAIL="t@t", GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
        return subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True, text=True,
                              env=env).stdout.strip()

    def blobless(self, tmp):
        origin = os.path.join(tmp, "origin")
        os.makedirs(os.path.join(origin, "src"))
        self.git(origin, "init", "-q", "-b", "main")
        self.git(origin, "config", "uploadpack.allowFilter", "true")
        self.git(origin, "config", "uploadpack.allowAnySHA1InWant", "true")
        Path(origin, "src", "a.rs").write_text("fn a() {}\n")
        self.git(origin, "add", ".")
        self.git(origin, "commit", "-q", "-m", "a")
        head = self.git(origin, "rev-parse", "HEAD")
        history = os.path.join(tmp, "history")
        os.makedirs(history)
        self.git(history, "init", "-q")
        self.git(history, "fetch", "-q", "--no-tags", "--filter=blob:none", f"file://{origin}",
                 "+refs/heads/main:refs/remotes/origin/main")
        return history, head

    def test_a_blobless_history_serves_the_file_without_a_contents_read(self):
        calls = []
        saved = risk.gh_run
        risk.gh_run = lambda args, attempts=3: calls.append(args[-1]) or "api\n"
        try:
            with tempfile.TemporaryDirectory() as tmp:
                history, head = self.blobless(tmp)
                got = risk.rust_sources("o/r", head, {"x": "src/a.rs", "y": "src/gone.rs"}, history)
        finally:
            risk.gh_run = saved
        self.assertEqual(got, {"x": "fn a() {}\n", "y": "api\n"})
        self.assertEqual(calls, [f"repos/o/r/contents/src/gone.rs?ref={head}"])

    def test_a_ref_git_lacks_falls_back_to_the_contents_api(self):
        saved = risk.gh_run
        risk.gh_run = lambda args, attempts=3: "api\n"
        try:
            with tempfile.TemporaryDirectory() as tmp:
                history, _head = self.blobless(tmp)
                got = risk.rust_sources("o/r", "f" * 40, {"x": "src/a.rs"}, history)
        finally:
            risk.gh_run = saved
        self.assertEqual(got, {"x": "api\n"})

if __name__ == "__main__":
    unittest.main()
