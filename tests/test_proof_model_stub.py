#!/usr/bin/env python3
"""Detector for the class "a Cloud chat proof reds on a real model's quota or login" (run 46320933731: the claude
proof stopped at "pick claude login", HTTP 429): the nightly's chat steps run --model-stub (no real model call), and
the stub's turn, logins and verdict hold their shape.

Leo, 2026-11-30: "id rather we just remove all the true calls to models" / "honestly cant we just simulate the response".
"""
import base64
import hashlib
import json
import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/cmux-next"))
sys.path.insert(0, str(ROOT / "tests/fixtures/model-stub"))
import claude_login_cache  # noqa: E402
import proof_model_stub  # noqa: E402
import importlib.util  # noqa: E402
import base64  # noqa: E402

_spec = importlib.util.spec_from_file_location("cloud_chat_matrix", ROOT / "scripts/cmux-next/cloud-chat-matrix.py")
matrix = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(matrix)

WORKFLOW = ROOT / ".github/workflows/cloud-chat-proof.yml"


class ProductionOnlyWorkflow(unittest.TestCase):
    def test_dispatch_uses_the_signed_production_job_and_requires_its_result(self):
        import os
        import subprocess

        import yaml

        workflow = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        flow = workflow[True]["workflow_dispatch"]["inputs"]["flow"]
        jobs = workflow["jobs"]
        self.assertEqual(flow["default"], "chat")
        self.assertIn("production-chat", flow["options"])
        self.assertIn("inputs.flow != 'production-chat'", jobs["resolve"]["if"])
        self.assertNotIn("production-chat", jobs["proof-staging"]["if"])
        self.assertIn("inputs.flow == 'production-chat'", jobs["proof-prod"]["if"])
        # RFD 0284: either form lays ci-stable scripts/ci: the ci-infra-overlay job's artifact, or .github/actions/ci-infra-lay in the job itself.
        self.assertTrue("ci-infra-overlay" in jobs["proof-prod"]["needs"]
                        or any("ci-infra-lay" in str(s.get("uses", "")) for s in jobs["proof-prod"]["steps"]))
        self.assertEqual(jobs["proof-prod"]["environment"]["name"], "cmux-next-cloud-journey")
        self.assertIn("inputs.flow == 'production-chat'", jobs["verdict"]["if"])

        verdict = jobs["verdict"]["steps"][0]["run"]
        for mode, staging, prod, status in (
            ("production-chat", "skipped", "success", 0),
            ("production-chat", "skipped", "failure", 1),
            ("production-chat", "skipped", "skipped", 1),
            ("production-chat", "success", "success", 1),
            ("chat", "success", "success", 0),
            ("chat", "skipped", "success", 1),
            ("github-pr-app", "success", "skipped", 0),
        ):
            with self.subTest(mode=mode, staging=staging, prod=prod):
                env = {**os.environ, "FLOW": mode, "STAGING": staging, "PROD": prod,
                       "CLEANUP_MACHINE": "", "PAUSED_CAPTURE": "false"}
                result = subprocess.run(["bash", "-ec", verdict], env=env, capture_output=True,
                                        text=True, timeout=10)
                self.assertEqual(result.returncode, status, result.stdout + result.stderr)


def chat_steps() -> list[str]:
    """The staging and prod "Cloud chat and reply" steps' text (env and run)."""
    text = WORKFLOW.read_text(encoding="utf-8")
    steps = re.split(r"\n      - name: ", text)
    return [s for s in steps if re.match(r"(Staging|Prod) Cloud chat and reply", s)]


class FixtureMachineTests(unittest.TestCase):
    def call(self, result=None, *, rpc_error=None, stdout=None):
        import subprocess
        from unittest.mock import patch
        reply = {"jsonrpc": "2.0", "id": 2}
        reply.update({"error": rpc_error} if rpc_error else {"result": result})
        output = stdout if stdout is not None else json.dumps({"id": 1, "result": {}}) + "\n" + json.dumps(reply)
        env = {"CMUX_CLOUD_V2_TOKEN_COMMAND": '["app-cmux","auth","token"]'}
        with patch.object(proof_model_stub.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, output, "")) as run:
            answer = proof_model_stub.create_machine("app-bridge", env, "proof-own")
        args, kwargs = run.call_args
        self.assertEqual(args[0], ["app-bridge", "mcp", "--all"])
        self.assertIs(kwargs["env"], env)
        request = json.loads(kwargs["input"].splitlines()[-1])
        self.assertEqual(request["params"], {"name": "machine_create", "arguments": {"name": "proof-own"}})
        self.assertGreater(kwargs["timeout"], 0)
        return answer

    def test_allocates_through_the_apps_authenticated_machine_api(self):
        code, out, err = self.call({"structuredContent": {"machine_id": "m-proof"}})
        self.assertEqual((code, json.loads(out), err), (0, {"machine_id": "m-proof"}, ""))

    def test_server_auth_or_admission_refusal_stays_a_failure(self):
        for reason in ("not_signed_in", "cloud_plan_required", "cloud_setup_required"):
            with self.subTest(reason=reason):
                code, out, err = self.call({"isError": True, "structuredContent": {
                    "error": {"code": reason, "message": "refused"}}})
                self.assertNotEqual(code, 0)
                self.assertEqual(out, "")
                self.assertEqual(json.loads(err)["code"], reason)

    def test_transport_or_missing_reply_cannot_be_a_machine(self):
        for kwargs in ({"rpc_error": {"code": -32601, "message": "unknown method"}},
                       {"stdout": '{"id":1,"result":{}}\ninvalid-json'}, {"result": {}}):
            with self.subTest(kwargs=kwargs):
                code, out, err = self.call(**kwargs)
                self.assertNotEqual(code, 0)
                self.assertEqual(out, "")
                self.assertTrue(err)

def browser_env(bin_dir: str) -> dict:
    """A PATH of BIN_DIR alone, holding the fakes and links to the few tools the browser step runs: a runner's own
    Chromium or Chrome (Linux runners ship them) must not stand in for a fake that fails."""
    import shutil
    for tool in ("mktemp", "tr", "grep", "sed", "head", "tail", "rm", "timeout"):
        found = shutil.which(tool, path="/usr/bin:/bin")
        if found and not Path(bin_dir, tool).exists():
            Path(bin_dir, tool).symlink_to(found)
    return {"PATH": bin_dir, "HOME": bin_dir}

class WorkflowCallsNoRealModel(unittest.TestCase):
    def test_both_chat_steps_run_the_stub(self):
        steps = chat_steps()
        self.assertEqual(len(steps), 2, "expected the staging and prod chat steps")
        for step in steps:
            self.assertIn("$PROOF_MODEL_STUB", step)
            self.assertIn("PROOF_MODEL_STUB: --model-stub", step)

    def test_no_real_login_reaches_a_chat_step(self):
        for step in chat_steps():
            for secret in ("CLAUDE_CODE_OAUTH_TOKEN", "CODEX_AUTH_JSON", "CMUX_JOURNEY_CLAUDE"):
                self.assertNotIn(f"secrets.{secret}", step)

    def test_empty_folder_turn_calls_this_folder_in_both_agents(self):
        import model_stub
        turn = proof_model_stub.script("https://example.com/", "M", None, "e.txt", "emptyab")
        model_stub.check_steps("turn", turn["steps"])
        results = ["/home/cmux/work\n", "/home/cmux/work is a live projection of x. It is not a git repository.", "projected=true\n"]
        call = model_stub.anthropic_tool_call(turn["steps"][1], ["Bash", "mcp__cmux-cloud-repos__this_folder"], "n", results[:1])
        self.assertEqual(call, {"name": "mcp__cmux-cloud-repos__this_folder", "input": {"path": "/home/cmux/work"}})
        self.assertEqual(model_stub.openai_tool_call(turn["steps"][1], ["exec_command", "cmux-cloud-repos__this_folder"],
                                                     "n", results[:1])["name"], "cmux-cloud-repos__this_folder")
        reply = model_stub.render(turn["steps"][-1]["text"], "n", results + ["Example Domain\nExample Domain\n"])
        self.assertIn("\nprojected=true /home/cmux/work is a live projection", reply)


def matrix_steps() -> list[str]:
    """The staging and prod "Cloud workspace matrix" steps' text (env and run)."""
    steps = re.split(r"\n      - name: ", WORKFLOW.read_text(encoding="utf-8"))
    return [s for s in steps if re.match(r"(Staging|Prod) Cloud workspace matrix", s)]


class MatrixCallsNoRealModel(unittest.TestCase):
    # Leo, 2026-11-30: "id rather we just remove all the true calls to models cuz we've basically got a handle on
    # what kinds of tools and folders they expect at this point".
    def test_every_proof_job_checks_out_the_stub(self):
        # run 46564607183 prod: "the check stub exited 2" (python cannot open model_stub.py: only scripts/ checked out)
        jobs = re.split(r"\n  (?=[a-z][a-z0-9-]*:\n)", WORKFLOW.read_text(encoding="utf-8"))
        proof_jobs = [j for j in jobs if "cloud-chat-proof.py" in j and "$PROOF_MODEL_STUB" in j]
        self.assertEqual(len(proof_jobs), 2, "expected proof-staging and proof-prod")
        for job in proof_jobs:
            checkout = job.split("- name: Checkout cmux", 1)[1].split("\n      - name:", 1)[0]
            if "sparse-checkout:" in checkout:
                self.assertIn("tests/fixtures/model-stub", checkout, job.splitlines()[0])

    def test_both_matrix_steps_run_the_stub_with_no_real_login(self):
        steps = matrix_steps()
        self.assertEqual(len(steps), 2, "expected the staging and prod matrix steps")
        for step in steps:
            self.assertIn("--model-stub", step)
            self.assertNotIn("secrets.CLAUDE_CODE_OAUTH_TOKEN", step)
            self.assertNotIn("secrets.CODEX_AUTH_JSON", step)
            self.assertNotIn("CMUX_JOURNEY_CLAUDE_OAUTH_POOL", step)

    def test_cell_turns(self):
        claude = matrix.stub_cell_script("claude", ask_word=True, projection=False, form="MATRIX_OK word=<the word>")
        self.assertEqual(claude["steps"][0]["tool"]["name"], "Grep")  # a file tool: the prompt forbids a shell
        self.assertEqual(claude["steps"][0]["tool"]["input"]["path"], matrix.WORD_FILE)
        self.assertEqual(claude["steps"][-1]["text"], "MATRIX_OK word={{result.0~(w[0-9a-f]{10})}}")
        codex = matrix.stub_cell_script("codex", ask_word=True, projection=False, form="MATRIX_OK word=<the word>")
        self.assertEqual(codex["steps"][0], {"shell": f"cat {matrix.WORD_FILE}"})
        empty = matrix.stub_cell_script("claude", ask_word=False, projection=False, form="MATRIX_OK")
        self.assertEqual(empty["steps"], [{"text": "MATRIX_OK"}])
        proj = matrix.stub_cell_script("claude", ask_word=True, projection=True, form="PROJECTION_OK")
        self.assertEqual(len(proj["steps"]), 3)
        for word in ("projection-edit.txt", "rm projection-delete.txt", "projection-rename-new.txt",
                     "projection-created.txt", "caseonly.txt"):
            self.assertIn(word, proj["steps"][1]["shell"])
        self.assertEqual(proj["steps"][-1]["text"], "PROJECTION_OK word={{result.0~(w[0-9a-f]{10})}}")

    def test_stub_route_fails_the_cell(self):
        cell = {"start_exit": 0, "model_stub": {"ok": False, "verdict": "no model request"}}
        self.assertIn("model stub route (no model request)", matrix.verdict(cell, "canary"))


class StubShape(unittest.TestCase):
    def test_codex_login_names_the_codex_client(self):
        token = json.loads(proof_model_stub.codex_login())["tokens"]["id_token"].split(".")[1]
        claims = json.loads(base64.urlsafe_b64decode(token + "=" * (-len(token) % 4)))
        self.assertEqual(claims["aud"], "app_EMoamEEZ73f0CkXaXp7hrann")
    def test_made_up_claude_login_passes_the_cache_check(self):
        self.assertTrue(claude_login_cache.valid(proof_model_stub.claude_login()))

    def test_codex_login_bearer_is_its_access_token(self):
        login = proof_model_stub.codex_login(now=1_700_000_000)
        self.assertEqual(proof_model_stub.bearer(False, login), json.loads(login)["tokens"]["access_token"])
        self.assertEqual(proof_model_stub.bearer(True, "tok"), "tok")

    def test_claude_login_is_one_acpmux_saves_without_asking_anthropic(self):
        # Run 46450242852: acpmux asked Anthropic about the made-up login, which refused it, so the proof's Claude
        # connection was never added. key_check.rs saves a login with the stub's prefix unasked.
        rs = proof_model_stub.ACPMUX_KEY_CHECK_RS.read_text(encoding="utf-8")
        self.assertIn(f'pub const MODEL_STUB_CLAUDE_TOKEN_PREFIX: &str = "{proof_model_stub.CLAUDE_LOGIN_PREFIX}";', rs)
        self.assertTrue(proof_model_stub.claude_login().startswith(proof_model_stub.CLAUDE_LOGIN_PREFIX))

    def test_codex_login_passes_acpmux_import_checks(self):
        # Run 46450289766: acpmux refused the stub's Codex login (chatgpt.wrong_client): its ID token had no `aud`.
        # The import (chatgpt/import.rs, jwt::unverified + claims_of) needs aud = CODEX_CLIENT_ID, a sub, an account.
        rs = proof_model_stub.ACPMUX_CODEX_CLIENT_RS.read_text(encoding="utf-8")
        self.assertIn(f'pub const CODEX_CLIENT_ID: &str = "{proof_model_stub.CODEX_CLIENT_ID}";', rs)
        tokens = json.loads(proof_model_stub.codex_login(now=1_700_000_000))["tokens"]
        body = tokens["id_token"].split(".")[1]
        claims = json.loads(base64.urlsafe_b64decode(body + "=" * (-len(body) % 4)))
        self.assertIn(proof_model_stub.CODEX_CLIENT_ID, claims["aud"])
        self.assertTrue(claims["sub"])
        self.assertTrue(claims["https://api.openai.com/auth"]["chatgpt_account_id"])
        self.assertTrue(tokens["refresh_token"] and tokens["access_token"])

    def test_turn_reads_folder_and_browser_then_replies(self):
        turn = proof_model_stub.script("https://example.com/?x=1", "MARK", "cmux-folder-proof.txt")
        steps = turn["steps"]
        self.assertEqual(steps[0], {"shell": "cat cmux-folder-proof.txt"})
        self.assertIn("agent-browser open", steps[1]["shell"])
        self.assertIn("for c in chromium-browser chromium google-chrome", steps[1]["shell"])  # the Cloud machine has no agent-browser
        self.assertTrue(steps[2]["text"].startswith("MARK title="))
        self.assertIn("folder={{result.0", steps[2]["text"])
        no_folder = proof_model_stub.script("https://example.com/", "MARK", None)["steps"]
        self.assertEqual(len(no_folder), 2)
        self.assertNotIn("folder=", no_folder[1]["text"])

    def test_reply_uses_a_single_line_browser_title(self):
        import model_stub

        turn = proof_model_stub.script("https://example.com/", "MARK", "proof.txt")
        template = turn["steps"][-1]["text"]
        self.assertEqual(model_stub.render(template, "nonce", ["folder123\n", "Example Domain\n"]),
                         "MARK title=Example Domain folder=folder123")
        codex = proof_model_stub.script("https://example.com/", "MARK", "proof.txt", codex=True)
        self.assertEqual(model_stub.render(codex["steps"][-1]["text"], "nonce", ["folder123\n", "Example Domain\n"]),
                         "\nMARK title=Example Domain folder=folder123")

    def test_browser_step_reads_the_title_without_agent_browser(self):
        # Run 48136781935 prod: the machine has Chromium but no agent-browser; the step still prints the page title.
        import subprocess, tempfile
        url = "https://example.com/?cmux_browser_proof=ab"
        with tempfile.TemporaryDirectory() as bin_dir:
            fake = Path(bin_dir, "chromium-browser")
            fake.write_text("#!/bin/sh\nprintf '<html><head><title>Example Domain</title></head>\\n<body></body></html>\\n'\n")
            fake.chmod(0o755)
            env = browser_env(bin_dir)
            done = subprocess.run(["/bin/sh", "-c", proof_model_stub.browser_shell(url)], env=env,
                                  capture_output=True, text=True, timeout=30)
            self.assertEqual((done.returncode, done.stdout), (0, "Example Domain\n"))
            fake.write_text("#!/bin/sh\nexit 1\n")
            done = subprocess.run(["/bin/sh", "-c", proof_model_stub.browser_shell(url)], env=env,
                                  capture_output=True, text=True, timeout=30)
            self.assertNotEqual(done.returncode, 0)

    def test_browser_step_falls_back_when_agent_browser_fails_and_says_why(self):
        # Run 48498004674: the browser step navigated and read no title, with no reason anywhere. An agent-browser
        # that fails falls back to Chromium (run with --no-sandbox, as a container needs); with no title at all the
        # step names each browser's last error line.
        import subprocess, tempfile
        url = "https://example.com/?cmux_browser_proof=ab"
        with tempfile.TemporaryDirectory() as bin_dir:
            ab = Path(bin_dir, "agent-browser")
            ab.write_text("#!/bin/sh\necho 'browser not installed' >&2\nexit 1\n")
            ab.chmod(0o755)
            fake = Path(bin_dir, "chromium-browser")
            fake.write_text("#!/bin/sh\ncase \"$*\" in *--no-sandbox*) ;; *) echo 'No usable sandbox' >&2; exit 1;; esac\n"
                            "printf '<html><head><title>Example Domain</title></head></html>\\n'\n")
            fake.chmod(0o755)
            env = browser_env(bin_dir)
            run = lambda: subprocess.run(["/bin/sh", "-c", proof_model_stub.browser_shell(url)], env=env,
                                         capture_output=True, text=True, timeout=30)
            done = run()
            self.assertEqual((done.returncode, done.stdout), (0, "Example Domain\n"))
            fake.write_text("#!/bin/sh\necho 'chromium crashed' >&2\nexit 1\n")
            done = run()
            self.assertNotEqual(done.returncode, 0)
            self.assertTrue(done.stdout.startswith("no browser read the page\n"))
            self.assertIn("browser not installed", done.stdout)
            self.assertIn("chromium crashed", done.stdout)

    def test_install_command_points_the_agent_and_says_ready(self):
        for claude in (True, False):
            cmd = proof_model_stub.install_command(claude, "nonce123", {"version": 1, "steps": []})
            self.assertTrue(cmd.endswith('echo "stub-ready $port"'))
            self.assertIn("nonce123", cmd)

    def test_claude_install_runs_the_machine_on_its_own_made_up_login(self):
        # Runs 46915890340, 47139937262, 47364826152: with no sign-in of its own the machine's Claude took the team
        # route, whose --settings outranks settings.json, so the stub logged nothing and the made-up login got a 401.
        key = proof_model_stub.claude_login()
        cmd = proof_model_stub.install_command(True, "nonce123", {"version": 1, "steps": []}, claude_key=key)
        self.assertIn(f'proof-model-stub-point.py "$port" {key};', cmd)
        program = proof_model_stub.CLAUDE_SETTINGS_PROGRAM
        self.assertIn("c['env']['ANTHROPIC_API_KEY'] = sys.argv[2]", program)
        self.assertIn(f"pathlib.Path({proof_model_stub.CLAUDE_CHOICE_DIR!r})", program)
        codex = proof_model_stub.install_command(False, "nonce123", {"version": 1, "steps": []}, claude_key=key)
        self.assertNotIn(key, codex)
        with self.assertRaises(ValueError):
            proof_model_stub.install_command(True, "n", {"version": 1, "steps": []}, claude_key="sk-ant-oat01-real")

    def test_claude_settings_program_writes_key_and_choice(self):
        import subprocess
        import tempfile
        with tempfile.TemporaryDirectory() as home:
            program = proof_model_stub.CLAUDE_SETTINGS_PROGRAM.replace("/home/cmux", home)
            subprocess.run([sys.executable, "-I", "-c", program, "4242", "sk-ant-oat01-proofstubabc"], check=True,
                           capture_output=True)
            env = json.loads(Path(home, ".claude/settings.json").read_text())["env"]
            self.assertEqual(env, {"ANTHROPIC_BASE_URL": "http://127.0.0.1:4242",
                                   "ANTHROPIC_API_KEY": "sk-ant-oat01-proofstubabc",
                           "ANTHROPIC_AUTH_TOKEN": "sk-ant-oat01-proofstubabc"})
            self.assertEqual(Path(home, ".config/cmux/agent-auth/claude").read_text(), "own\n")
            # No key (a caller with no made-up login): only the base URL, and no choice is recorded.
            Path(home, ".claude/settings.json").unlink()
            Path(home, ".config/cmux/agent-auth/claude").unlink()
            subprocess.run([sys.executable, "-I", "-c", program, "4243"], check=True, capture_output=True)
            env = json.loads(Path(home, ".claude/settings.json").read_text())["env"]
            self.assertEqual(env, {"ANTHROPIC_BASE_URL": "http://127.0.0.1:4243"})
            self.assertFalse(Path(home, ".config/cmux/agent-auth/claude").exists())

    def test_choice_dir_is_acpmux_and_the_journeys(self):
        rs = (ROOT / "cmux-tui/crates/acpmux/src/codex_cloud_auth.rs").read_text(encoding="utf-8")
        rel = re.search(r'pub\(crate\) const CHOICE_DIR: &str = "([^"]+)";', rs).group(1)
        self.assertEqual(proof_model_stub.CLAUDE_CHOICE_DIR, "/home/cmux/" + rel)
        journey = (ROOT / "scripts/cmux-next/cloud-journey.ts").read_text(encoding="utf-8")
        self.assertIn(f'export const GUEST_AGENT_AUTH_DIR = "{proof_model_stub.CLAUDE_CHOICE_DIR}";', journey)

    def test_ci_model_stub_marker_is_acpmux_and_install_writes_it(self):
        # The app sends the team route itself for a team account, so the machine's daemon sets it and the delivered
        # login aside only while this marker names the loopback stub (key_check.rs CI_MODEL_STUB_FILE).
        rs = proof_model_stub.ACPMUX_KEY_CHECK_RS.read_text(encoding="utf-8")
        self.assertIn(f'pub const CI_MODEL_STUB_FILE: &str = "{proof_model_stub.CI_MODEL_STUB_FILE}";', rs)
        cmd = proof_model_stub.install_command(True, "nonce", {"version": 1, "steps": []})
        self.assertIn(proof_model_stub.ci_marker_command("$port"), cmd)
        self.assertLess(cmd.index(proof_model_stub.CI_MODEL_STUB_FILE), cmd.index("stub-ready"))
        self.assertIn(f"{proof_model_stub.CLAUDE_CHOICE_DIR}/{proof_model_stub.CI_MODEL_STUB_FILE}",
                      proof_model_stub.ci_marker_command("4243"))

    def test_check_stub_starts_and_answers(self):
        import tempfile
        import urllib.request
        with tempfile.TemporaryDirectory() as home:
            proc, base, why = proof_model_stub.start_check_stub(home, wait_s=10)
            self.assertIsNotNone(proc, why)
            try:
                with urllib.request.urlopen(f"{base}/v1/models", timeout=5) as r:
                    self.assertEqual(r.status, 200)
            finally:
                proc.kill()
                proc.wait()

    def test_verdict(self):
        want = "tok"
        sha = hashlib.sha256(want.encode()).hexdigest()
        row = lambda **kw: json.dumps({"method": "POST", "step": 0, "protocol": "anthropic", **kw})  # noqa: E731
        ok, cause, summary = proof_model_stub.verdict("\n".join([row(cred_sha256=sha), row(cred_sha256="x", side=True)]), want)
        self.assertTrue(ok, cause)
        self.assertEqual(summary["turn_requests"], 1)
        ok, cause, _ = proof_model_stub.verdict("", want)
        self.assertFalse(ok)
        self.assertIn("no model request", cause)
        ok, cause, _ = proof_model_stub.verdict(row(cred_sha256="other"), want)
        self.assertFalse(ok)
        self.assertIn("did not carry the login", cause)


if __name__ == "__main__":
    unittest.main()
