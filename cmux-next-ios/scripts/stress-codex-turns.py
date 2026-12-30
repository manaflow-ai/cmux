#!/usr/bin/env python3
"""Records CmuxMobileLive/StressCodexTurns.swift: the Codex turns the phone's stress peer replays.

The turns are the Rust mock Codex (`cmux-mock-codex`) run through acpmux's Codex bridge and
wrapped as acpmux journals them; the mock crate's `acpmux_records` test writes them:

    CMUX_MOCK_CODEX_WRITE_TURNS=/tmp/turns.json cargo test -p cmux-mock-codex --test it_bridge -- acpmux_records::
    cmux-next-ios/scripts/stress-codex-turns.py /tmp/turns.json

The phone's stress peer (`StressCodexMac`) replays them over acpmux's protocol. The file is a
recorded fixture, as a golden transcript is: nothing regenerates it, and the phone replays what
was recorded until someone records again (after the bridge's output changes). It is a DEBUG-only
Swift source, not a bundle resource, so Release builds carry none of it.
"""

import json
import pathlib
import sys

OUT = pathlib.Path(__file__).resolve().parent.parent / "CmuxMobileKit/Sources/CmuxMobileLive/StressCodexTurns.swift"


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    doc = json.loads(pathlib.Path(sys.argv[1]).read_text())
    turns = doc.get("turns") or []
    if not turns or "mock" in json.dumps(turns).lower():
        print("no turns, or a turn names the mock", file=sys.stderr)
        return 1
    text = json.dumps(doc, separators=(",", ":"), ensure_ascii=False)
    delimiter = "#" * 3
    if f'"{delimiter}' in text:
        print("the JSON holds the raw string's delimiter", file=sys.stderr)
        return 1
    lines = [
        "// DEBUG and Demo builds only: the stress peer's Codex turns, a recorded fixture.",
        "// Recorded with cmux-next-ios/scripts/stress-codex-turns.py (its doc says how to record again).",
        "#if DEBUG",
        "import CmuxMobileAgentChat",
        "import Foundation",
        "",
        "/// Codex turns as acpmux journals them (cmux-mock-codex through acpmux's Codex bridge, the",
        f"/// mock crate's `acpmux_records` test): {len(turns)} turns. `StressCodexMac` replays them.",
        "enum StressCodexTurns {",
        f'    static let json = {delimiter}"""',
        text,
        f'"""{delimiter}',
        "",
        "    static let document: JSONValue = (try? JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))) ?? .null",
        "}",
        "#endif",
        "",
    ]
    OUT.write_text("\n".join(lines))
    print(f"{OUT}: {len(turns)} turns, {len(text)} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
