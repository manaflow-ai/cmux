"""The app half of scripts/measure/cloud-chat-switch-proof.sh (ask-17e4ae3662, Austin via Leo).

  cloud-chat-switch-proof.py run --app APP --pid-file F --control-socket S --folder DIR --bad-folder DIR --out DIR

Leo's words: "when we do a "transition" to a cloud chat it likes blinks out and then changes the chat", "make sure
that the model picker reflects the model and reasonjg that we sent out the cloud chat under", "We need to be much
better at surfacing right errors (ie cloud machine did not start, repo did not clone, claude has no more usage etc)".

  switch  a chat started on this Mac with a model and effort that are not the defaults (MODEL, EFFORT), shown in the
          copy's window; its composer read (shot + AX outline), then `cmux chat move SID --on cloud` while the tree is
          read again and again: a read with neither the chat's reply nor its composer is a blank; after the move the
          picker must still name MODEL and EFFORT, and `cmux chat info` must too
  clone   `cmux cloud start-chat --cwd BAD` on a folder whose origin is a GitHub repo that does not exist: the answer's
          error code, and the app's card for it (shot + outline): the headline "The repository did not clone" and its
          next step "Check the repository URL ..." (webviews Localizable cloudStart.failed.repoDidNotClone, .next.repoAccess)
  drill   the two failures no real start can be made to hit on demand, a machine that did not start and an agent out of
          usage, through the bundled CLI's own fault drill (CMUX_CLOUD_FAULT=StartFailed / AgentLimit, start_fault.rs):
          that start attempt does not run and answers the error the start path builds for that class, so no machine
          starts. The answer must carry the named code (cloud.start_failed, agent.limit_reached) and details.injected.
          The app's chat pane starts natively (CloudStartChat.swift), where the drill does not reach, so the card's
          headline and next step for those two codes are proven by cmux-cloud-start-core surface/tests.rs
          (each_of_the_asked_failures_names_what_failed_and_the_next_step) and webviews cloudStartProgress.test.ts.
Prints CSW PASS/FAIL lines; result.json holds every read. Exit 0 every check passed, 1 a product failure, 3 the rig's.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import re
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent


def load(name: str, file: str):
    spec = importlib.util.spec_from_file_location(name, HERE / file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


cmr = load("cmr", "cloud-mvp-nightly-readback.py")
cmv = load("cmv", "chat-move-nightly-readback.py")
lkr = cmr.lkr

MODEL, MODEL_WORD = "claude-haiku-5-5", "Haiku"  # not the harness default (Opus)
EFFORT, EFFORT_WORD = "low", "Low"
REPLY = "PINEAPPLE"
# The card #63855 shows for a repo that did not clone (English; the fleet Macs run the app in English).
CLONE_HEADLINE = "The repository did not clone"
CLONE_NEXT = "Check the repository URL"
DRILLS = (("StartFailed", "cloud.start_failed", "machine"), ("AgentLimit", "agent.limit_reached", "usage"))
PICKER = re.compile(r"\b(Opus|Sonnet|Haiku|Fable|GPT|Codex|Gemini)\b|\b(Low|Medium|High|Max|xhigh)\b", re.I)


def verdict(name: str, ok: bool, detail: str) -> None:
    print(f"CSW {'PASS' if ok else 'FAIL'} {name}: {detail}", flush=True)


def picker_texts(seen: list) -> list:
    return sorted({cmr.text_of(e)[:120] for e in seen if PICKER.search(cmr.text_of(e) or "")})


def chat_info(cli: str, env: dict, sid: str, out: Path, name: str) -> dict:
    for words in (["chat", "info", sid, "--json"], ["chat", "show", sid, "--json"], ["chat", "ls", "--json"]):
        code, answer, text = cmv.call(cli, env, words, timeout=60)
        (out / f"{name}-{words[1]}.json").write_text(f"exit {code}\n{text}\n")
        if code == 0:
            return {"words": words[:2], "text": text}
    return {"words": None, "text": ""}


def step_switch(cli: str, env: dict, pid: int, folder: str, out: Path) -> dict:
    step: dict = {"step": "switch", "model": MODEL, "effort": EFFORT}
    words = ["chat", "--on", "here", "--cwd", folder, "--name", "csw-switch", "--model", MODEL,
             "--effort", EFFORT, "--mode", "bypassPermissions", "--json",
             "--prompt", f"Reply with only the word {REPLY.lower()} in capital letters."]
    code, answer, text = cmv.call(cli, env, words, timeout=300)
    (out / "switch-start.json").write_text(f"exit {code}\n{text}\n")
    body = cmv.payload(answer)
    sid = str(body.get("chat") or body.get("session_id") or body.get("sessionId") or body.get("id") or "")
    if code != 0 or not sid:
        raise cmr.ProductFailure(f"switch: the local chat did not start (exit {code}): {text[:400]}")
    step["sid"] = sid
    seen = lkr.wait_for(lambda: (lambda s: s if cmr.has_text(s, REPLY) else None)(cmr.nodes(pid)), 240, step=1) \
        or cmr.nodes(pid)
    cmr.require_tree(seen, "switch: the local chat")
    step["reply_local"] = cmr.has_text(seen, REPLY)
    step["picker_before"] = picker_texts(seen)
    step["before"] = cmr.dump(pid, out / "switch", "01-local", seen)
    step["info_before"] = chat_info(cli, env, sid, out, "info-before")

    samples: list = []
    result: dict = {}

    def mover():
        t0 = time.monotonic()
        result["answer"] = cmv.call(cli, env, ["chat", "move", sid, "--on", "cloud", "--json"], timeout=900)
        result["ms"] = round((time.monotonic() - t0) * 1000)

    t0 = time.monotonic()
    thread = threading.Thread(target=mover, daemon=True)
    thread.start()
    n = 0
    while thread.is_alive() or time.monotonic() - t0 < 20 + (result.get("ms", 0) / 1000):
        if time.monotonic() - t0 > 960:
            break
        s = cmr.nodes(pid)
        n += 1
        row = {"t_s": round(time.monotonic() - t0, 2), "nodes": len(s), "reply": bool(cmr.has_text(s, REPLY)),
               "composer": bool(cmr.composer(s)), "picker": picker_texts(s)}
        if not row["reply"] and not row["composer"]:
            row["blank"] = True
            row["shot"] = cmr.dump(pid, out / "switch", f"02-blank-{n:03d}", s)["shots"]
        elif n % 5 == 1:
            row["shot"] = cmr.dump(pid, out / "switch", f"02-moving-{n:03d}", s)["shots"]
        samples.append(row)
    thread.join(timeout=5)
    mcode, manswer, mtext = result.get("answer", (124, {}, "no answer"))
    (out / "switch-move.json").write_text(f"exit {mcode}\n{mtext}\n")
    step["move_exit"], step["move_ms"] = mcode, result.get("ms")
    moved_err = cmv.error_of(manswer, mtext) if mcode != 0 else {}
    step["move_code"], step["move_message"] = moved_err.get("code"), moved_err.get("message", "")[:600]
    step["samples"] = samples
    step["blank_samples"] = sum(1 for r in samples if r.get("blank"))
    seen = cmr.nodes(pid)
    step["after"] = cmr.dump(pid, out / "switch", "03-cloud", seen)
    step["picker_after"] = picker_texts(seen)
    step["reply_after"] = cmr.has_text(seen, REPLY)
    step["info_after"] = chat_info(cli, env, sid, out, "info-after")
    return step


def step_clone(cli: str, env: dict, pid: int, bad: str, out: Path) -> dict:
    step: dict = {"step": "clone", "folder": bad}
    words = ["cloud", "start-chat", "--cwd", bad, "--chat-name", "csw-clone", "--prompt", "Reply with only ok.",
             "--json", "--timeout", "600"]
    code, answer, text = cmv.call(cli, env, words, timeout=660)
    (out / "clone-start.json").write_text(f"exit {code}\n{text}\n")
    err = cmv.error_of(answer, text)
    step.update({"exit": code, "code": err.get("code"), "message": err.get("message", "")[:600],
                 "surface": err.get("details", {}).get("surface"), "answer_tail": text[-800:]})
    time.sleep(5)
    seen = cmr.nodes(pid)
    step["card"] = cmr.dump(pid, out / "clone", "01-card", seen)
    step["card_headline"] = bool(cmr.has_text(seen, CLONE_HEADLINE))
    step["card_next"] = bool(cmr.has_text(seen, CLONE_NEXT))
    return step


def step_drill(cli: str, env: dict, folder: str, out: Path, fault: str) -> dict:
    """One start with the CLI's fault drill set to `fault`: no attempt runs, the class's error comes back."""
    step: dict = {"step": "drill", "fault": fault}
    words = ["cloud", "start-chat", "--cwd", folder, "--chat-name", f"csw-drill-{fault.lower()}", "--prompt",
             "Reply with only ok.", "--json", "--timeout", "120"]
    code, answer, text = cmv.call(cli, {**env, "CMUX_CLOUD_FAULT": fault}, words, timeout=180)
    (out / f"drill-{fault}.json").write_text(f"exit {code}\n{text}\n")
    err = cmv.error_of(answer, text)
    step.update({"exit": code, "code": err.get("code"), "message": err.get("message", "")[:600],
                 "injected": err.get("details", {}).get("injected") is True, "answer_tail": text[-800:]})
    return step


def run(args) -> int:
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    pid = int(lkr.wait_for(lambda: Path(args.pid_file).is_file() and Path(args.pid_file).read_text().strip(), 60) or 0)
    receipt: dict = {"steps": []}
    status = 0
    try:
        sock = lkr.wait_for(lambda: lkr.control_socket(pid, args.control_socket), 120, step=0.5) if pid else None
        if not sock:
            print("CSW FAIL rig: the copy's control socket never answered")
            return 3
        time.sleep(6)
        cli, env = cmv.cli_of(Path(args.app), args.control_socket)
        ok, why = cmv.app_health(cli, env, out)
        print(f"CSW app health: {'answered' if ok else 'none'}: {why}", flush=True)
        sw = step_switch(cli, env, pid, args.folder, out)
        receipt["steps"].append(sw)
        local_ok = bool(sw["reply_local"]) and any(MODEL_WORD.lower() in t.lower() for t in sw["picker_before"])
        verdict("switch.local", local_ok, f"reply {sw['reply_local']!r}; picker {sw['picker_before']}")
        verdict("switch.move", sw["move_exit"] == 0, f"exit {sw['move_exit']} in {sw['move_ms']} ms"
                + (f" code {sw.get('move_code')} message {sw.get('move_message', '')[:200]!r}" if sw["move_exit"] else ""))
        verdict("switch.no_blank", sw["blank_samples"] == 0,
                f"{sw['blank_samples']} of {len(sw['samples'])} reads had neither the reply nor the composer")
        kept = any(MODEL_WORD.lower() in t.lower() for t in sw["picker_after"]) \
            and any(re.search(rf"\b{EFFORT_WORD}\b", t, re.I) for t in sw["picker_after"])
        verdict("switch.picker_kept", kept, f"before {sw['picker_before']} after {sw['picker_after']}")
        info = sw["info_after"]["text"]
        info_ok = MODEL in info and EFFORT in info.lower()
        verdict("switch.info_kept", info_ok,
                f"{sw['info_after']['words']}: model {MODEL in info}, effort {EFFORT in info.lower()}")
        cl = step_clone(cli, env, pid, args.bad_folder, out)
        receipt["steps"].append(cl)
        verdict("clone.named", cl["code"] in ("cloud.clone_failed", "seed.clone_failed"),
                f"exit {cl['exit']} code {cl['code']} surface {cl['surface']} message {cl['message'][:200]!r}")
        card = cl["card_headline"] and cl["card_next"]
        verdict("clone.card", card, f"headline {CLONE_HEADLINE!r} {cl['card_headline']}, next {CLONE_NEXT!r} {cl['card_next']}")
        checks = [local_ok, sw["move_exit"] == 0, sw["blank_samples"] == 0, kept, info_ok,
                  cl["code"] in ("cloud.clone_failed", "seed.clone_failed"), card]
        for fault, want, word in DRILLS:
            dr = step_drill(cli, env, args.folder, out, fault)
            receipt["steps"].append(dr)
            ok = dr["exit"] != 0 and dr["code"] == want and dr["injected"] and word in dr["message"].lower()
            verdict(f"drill.{fault}", ok, f"exit {dr['exit']} code {dr['code']} injected {dr['injected']} "
                    f"message {dr['message'][:200]!r}")
            checks.append(ok)
        status = 0 if all(checks) else 1
    except cmr.RigFailure as error:
        print(f"CSW FAIL rig: {error}")
        receipt["error"] = str(error)
        status = 3
    except cmr.ProductFailure as error:
        print(f"CSW FAIL product: {error}")
        receipt["error"] = str(error)
        status = 1
    finally:
        (out / "result.json").write_text(json.dumps(receipt, indent=2, default=str) + "\n")
    return status


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=["run"])
    for flag in ("--app", "--pid-file", "--control-socket", "--folder", "--bad-folder", "--out"):
        parser.add_argument(flag, required=True)
    return run(parser.parse_args())


if __name__ == "__main__":
    raise SystemExit(main())
