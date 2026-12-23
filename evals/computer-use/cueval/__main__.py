# SPDX-License-Identifier: MIT
"""python3 -m cueval <command>; run from evals/computer-use. See README.md."""

from __future__ import annotations

import argparse
import json
import sys

from . import incremental, multi_agent, report, runner, scoreboard, selftest, tooltier
from .tasks import load_tasks


def main(argv=None) -> int:
    p = argparse.ArgumentParser(prog="cueval")
    sub = p.add_subparsers(dest="cmd", required=True)

    s = sub.add_parser("selftest", help="prove the harness against the fake MCP server (no display, no model)")
    s.add_argument("--out")

    t = sub.add_parser("tools", help="the deterministic tool tier against one arm (needs a display: Xvfb on Linux)")
    t.add_argument("--arm", required=True)
    t.add_argument("--out", default="out")
    t.add_argument("--settle", type=float, default=0.5, help="seconds to wait before reading a state that must not change")

    m = sub.add_parser("multi-agent", help="two scripted agents, two windows and a person, leases off and on (needs a display)")
    m.add_argument("--arm", default="cmux-cu")
    m.add_argument("--out", default="out")
    m.add_argument("--settle", type=float, default=0.3)

    ax = sub.add_parser("ax", help="a helper app in a cmux pane against its own window, by accessibility (a leased Mac)")
    ax.add_argument("--condition", required=True, choices=["direct", "direct-first", "copy", "copy-new", "standalone"],
                    help="copy-new: this cmux with a helper that withholds its elements, so the pane shows its copy")
    ax.add_argument("--app", required=True, help="the .app whose bundled sample has the reminders helper")
    ax.add_argument("--helper-from", metavar="APP", help="take the sample helper from another .app")
    ax.add_argument("--axclient", required=True, help="ax/axclient.swift, built")
    ax.add_argument("--cua-driver", required=True)
    ax.add_argument("--rounds", type=int, default=4)
    ax.add_argument("--session", type=int, default=0)
    ax.add_argument("--only", help="a pattern of task names")
    ax.add_argument("--clients", help="only these clients, by name, with commas")
    ax.add_argument("--tool", action="append", default=[], metavar="NAME=PATH", help="another client (ax_clients.py), more than once")
    ax.add_argument("--serve", action="store_true", help="the test Mac's side of ax-agent")
    ax.add_argument("--notes", action="store_true", help="what a tool author meets: processes, notifications, menus, a frozen helper")
    ax.add_argument("--moves", action="store_true", help="how long a held element's frame stays old after the window or pane moves")
    ax.add_argument("--focus", action="store_true", help="which element a client is told has the focus, in a helper's field and after it")
    ax.add_argument("--scroll", type=int, metavar="TRIALS", help="where the time goes when Peekaboo scrolls to a row, step by step")
    ax.add_argument("--grid", metavar="STATES", help="every action in these window states (ax_grid.py), to compare two builds")
    ax.add_argument("--typesafe", metavar="PYTHON", help="with --ocr: also look through typesafe-computer-use, installed in this Python")
    ax.add_argument("--ocr", type=int, metavar="LOOKS", help="the screenshot, OCR and click tier instead, LOOKS per scroll speed")
    ax.add_argument("--out", default="out")

    ag = sub.add_parser("ax-agent", help="the same app by a Claude model, run where models may be called, acting over ssh")
    ag.add_argument("--condition", required=True)
    ag.add_argument("--serve", required=True, help="command that runs `cueval ax --serve` on the test Mac")
    ag.add_argument("--driver", required=True, help="command that runs the computer-use MCP server on the test Mac")
    ag.add_argument("--model", required=True)
    ag.add_argument("--trials", default="0,1,2")
    ag.add_argument("--out", default="out")

    ls = sub.add_parser("list", help="list tasks")
    ls.add_argument("--split", default="all")

    helps = {"run": "run agent task evals", "prereg": "write a pre-registration file",
             "plan": "print which cases an incremental run would run and which it would carry (runs nothing)"}
    for name in ("run", "prereg", "plan"):
        r = sub.add_parser(name, help=helps[name])
        r.add_argument("--arms", default="cmux-cu,cua-driver-0.38.0")
        # claude and codex are driven from here; any other name is an agent that does each trial itself
        # (runner.run_external: it reads OUT/logs/external/task.json and writes done.json)
        r.add_argument("--agent", default="claude")
        r.add_argument("--model", required=True)
        r.add_argument("--trials", type=int, default=5)
        r.add_argument("--tasks", help="comma list of task ids (default: every task of the split on this platform)")
        r.add_argument("--split", default="dev", choices=["dev", "heldout", "all"])
        r.add_argument("--max-turns-cap", type=int)
        r.add_argument("--seed", type=int, default=1)
        if name in ("run", "plan"):
            r.add_argument("--out", default="out")
            r.add_argument("--prereg")
            r.add_argument("--incremental", nargs="?", const="", default=None, metavar="LEDGER",
                           help="skip cases whose inputs and last pass are unchanged (ledger: OUT/ledger.json)")
            r.add_argument("--rev", help="the build under test, recorded in the ledger")
        else:
            r.add_argument("--out", default="prereg.json")
            r.add_argument("--primary", default="success rate, cmux-cu minus cua-driver-0.38.0, Newcombe 95% CI")
            r.add_argument("--hypothesis", default="")

    rp = sub.add_parser("report", help="render out/report.html")
    rp.add_argument("--out", default="out")
    rp.add_argument("--runs", help="comma list of agent run ids for both reports (omits tool tier; default: every run in --out)")
    rp.add_argument("--reparse", action="store_true", help="rebuild calls.jsonl from the stored stream logs first")

    sb = sub.add_parser("scoreboard", help="append OUT's newest run to the HQ scoreboard (BOARD/computer-use.{jsonl,md})")
    sb.add_argument("--out", default="out")
    sb.add_argument("--suite", required=True, help="cueval, tools, multi-agent, or an external suite's name")
    sb.add_argument("--rev", required=True)
    sb.add_argument("--board", required=True, help="the directory of the page (cmuxterm-hq docs/evals)")
    sb.add_argument("--run", help="the agent run id (default: the newest in --out)")
    sb.add_argument("--note")

    lg = sub.add_parser("ledger", help="fold OUT's newest run (trials done outside `cueval run`) into an incremental ledger")
    lg.add_argument("--out", default="out")
    lg.add_argument("--ledger", required=True, help="the ledger file, kept across runs (outside OUT, which a run may start fresh)")
    lg.add_argument("--run", help="the agent run id (default: the newest in --out)")
    lg.add_argument("--rev", help="the build under test, recorded in the ledger")
    lg.add_argument("--max-turns-cap", type=int)

    a = p.parse_args(argv)
    if a.cmd == "scoreboard":
        entry = scoreboard.entry_for_out(a.out, a.suite, a.rev, a.run, a.note)
        jsonl, md = scoreboard.append(entry, a.board)
        print(f"{entry['ok']}/{entry['n']} ran {entry['ran']} carried {entry['carried']}: appended to {jsonl}, {md}")
        return 0
    if a.cmd == "ledger":
        import os
        run_id, n = incremental.record_results(os.path.join(a.out, "results.jsonl"), a.ledger, a.run, a.rev,
                                               a.max_turns_cap)
        cases = incremental.load(a.ledger)["cases"]
        retired = sum(int(c.get("streak", 0)) >= incremental.retire_n() for c in cases.values())
        print(f"ledger: run {run_id}: {n} cases recorded into {a.ledger} ({retired} of {len(cases)} retired)")
        return 0
    if a.cmd == "selftest":
        return selftest.main(a.out)
    if a.cmd == "ax-agent":
        from . import ax_agent
        ax_agent.run(a.condition, a.serve, a.driver, a.model, [int(t) for t in a.trials.split(",")], a.out)
        return 0
    if a.cmd == "ax":
        from . import ax_focus, ax_grid, ax_moves, ax_notes, ax_ocr, ax_scroll, ax_tier
        if a.serve:
            ax_tier.serve(a.condition, a.app, a.out, a.axclient, a.cua_driver, a.session)
            return 0
        if a.notes:
            ax_notes.run(a.condition, a.app, a.out, a.axclient, a.cua_driver, a.session)
            return 0
        if a.moves:
            ax_moves.run(a.condition, a.app, a.out, a.axclient, a.cua_driver, a.session, a.only, a.helper_from)
            return 0
        if a.grid:
            ax_grid.run(a.condition, a.app, a.out, a.axclient, a.cua_driver, a.grid, a.rounds, a.session, a.only, a.clients, a.tool)
            return 0
        if a.scroll:
            ax_scroll.run(a.condition, a.app, a.out, a.axclient, a.cua_driver, a.scroll, a.session, a.tool)
            return 0
        if a.focus:
            ax_focus.run(a.condition, a.app, a.out, a.axclient, a.cua_driver, a.rounds, a.session)
            return 0
        if a.ocr:
            ax_ocr.run(a.condition, a.app, a.out, a.axclient, a.cua_driver, a.ocr, a.session, a.typesafe)
            return 0
        ax_tier.run(a.condition, a.app, a.out, a.axclient, a.cua_driver, a.rounds, a.session, a.only, a.clients, a.tool, a.helper_from)
        return 0
    if a.cmd == "tools":
        rs = tooltier.run(a.arm, a.out, settle=a.settle)
        for r in rs:
            print(f"{'PASS' if r['ok'] else 'FAIL'} {r['case']:24} {r['detail'][:140]}")
        print(f"{sum(r['ok'] for r in rs)}/{len(rs)} passed; report: {report.render(a.out)}")
        return 0 if all(r["ok"] for r in rs) else 1
    if a.cmd == "multi-agent":
        proven, rows = multi_agent.run(a.arm, a.out, settle=a.settle)
        for r in rows:
            print(f"{'PASS' if r['ok'] else 'FAIL'} {r['scenario']:22} leases={r['leases']:8} "
                  f"interference={r.get('interference')} throughput_tpm={r.get('throughput_tpm')} "
                  f"person_undisturbed={r.get('person_undisturbed')} wait_wake_ms={r.get('wait_wake_ms')}")
        print("proven: every scenario fails without leases and passes with them" if proven
              else "NOT proven: a scenario passed without leases or failed with them")
        return 0 if proven else 1
    if a.cmd == "list":
        for t in load_tasks(split=a.split):
            print(f"{t['id']:28} {t['split']:8} {','.join(t['platforms']):20} {t['title']}")
        return 0
    if a.cmd == "report":
        if a.reparse:
            runner.reparse(a.out)
        run_ids = a.runs.split(",") if a.runs else None
        print(report.text_summary(a.out, run_ids))
        print(f"report: {report.render(a.out, run_ids=run_ids)}")
        return 0
    arms = a.arms.split(",")
    ids = a.tasks.split(",") if a.tasks else None
    if a.cmd == "prereg":
        from . import platform_env
        tasks = load_tasks(ids, a.split, platform_env.platform_name())
        reg = runner.digest(tasks, arms, a.agent, a.model, a.trials, a.max_turns_cap)
        reg.update(primary_metric=a.primary, hypothesis=a.hypothesis, task_ids=[t["id"] for t in tasks], arms_list=arms)
        with open(a.out, "w") as f:
            json.dump(reg, f, indent=2)
        print(f"wrote {a.out} (digest {reg['digest'][:12]}); commit it before the run")
        return 0
    ledger = None
    if a.incremental is not None:
        import os
        ledger = a.incremental or os.path.join(a.out, "ledger.json")
    if a.cmd == "plan":
        from . import arms as armsmod, platform_env
        plat = platform_env.platform_name()
        tasks = load_tasks(ids, a.split, plat)
        cases = [(arm, t["id"], incremental.case_hash(t, armsmod.load_arm(arm), a.agent, a.model, plat,
                                                      a.max_turns_cap)) for t in tasks for arm in arms]
        to_run, carried = incremental.plan(cases, incremental.load(ledger or "out/ledger.json"), a.trials)
        for arm, task in to_run:
            print(f"RUN   {arm:20} {task}")
        for c in carried:
            print(f"CARRY {c['arm']:20} {c['task']:28} {c['ok']}/{c['n']} from {c['run_id']} ({c['wall_s']}s)")
        print(f"{len(to_run)} to run, {len(carried)} carried, ~{sum(c.get('wall_s') or 0 for c in carried):.0f}s saved")
        return 0
    runner.run(arms, a.agent, a.model, a.trials, a.out, ids, a.split, a.seed, a.prereg, a.max_turns_cap,
               incremental=ledger, rev=a.rev)
    print(report.text_summary(a.out))
    print(f"report: {report.render(a.out)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
