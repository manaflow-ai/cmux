#!/usr/bin/env python3
"""Print the nightly reel's step summary: REEL_JSON (reel.py's report) and REEL_LOG (its --publish log).

raw.githubusercontent.com shows the reel's index.html as text, so the summary carries the clip list itself.
Usage: reel_summary.py REEL_JSON REEL_LOG >> "$GITHUB_STEP_SUMMARY"
"""
import json
import sys


def main(report_path: str, log_path: str) -> None:
    with open(report_path, encoding="utf-8") as f:
        report = json.load(f)
    with open(log_path, encoding="utf-8") as f:
        urls = [line.strip() for line in f if line.startswith("https://")]
    reel = next((url for url in urls if url.endswith("/reel.mp4")), None)
    print(f"### cmux NEXT nightly reel, build {report['build']}\n")
    print(f"[Reel (mp4)]({reel})\n" if reel else "No pull request in this build has a tour clip.\n")
    print("| PR | Title | Clip |\n| --- | --- | --- |")
    for pr in report["prs"]:
        title = str(pr.get("title", "")).replace("|", "\\|").replace("\n", " ")
        clip = pr.get("clip", "")
        cell = f"[{pr.get('tour') or 'clip'}]({clip})" if clip.startswith("https://") else "no clip"
        print(f"| #{pr['pr']} | {title} | {cell} |")


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
