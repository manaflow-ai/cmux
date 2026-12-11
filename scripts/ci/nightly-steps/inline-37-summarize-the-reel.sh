#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job publish-nightly-reel).
set -e
# The page the reel lists its clips on: raw.githubusercontent.com shows
# index.html as text, so the summary carries the list itself.
python3 - "$RUNNER_TEMP/reel/reel.json" "$RUNNER_TEMP/reel.log" >> "$GITHUB_STEP_SUMMARY" <<'PY'
import json, sys
report = json.load(open(sys.argv[1]))
urls = [line.strip() for line in open(sys.argv[2]) if line.startswith("https://")]
reel = next((url for url in urls if url.endswith("/reel.mp4")), None)
print(f"### cmux NEXT nightly reel, build {report['build']}\n")
print(f"[Reel (mp4)]({reel})\n" if reel else "No pull request in this build has a tour clip.\n")
print("| PR | Title | Clip |\n| --- | --- | --- |")
for pr in report["prs"]:
    title = str(pr.get("title", "")).replace("|", "\\|").replace("\n", " ")
    clip = pr.get("clip", "")
    cell = f"[{pr.get('tour') or 'clip'}]({clip})" if clip.startswith("https://") else "no clip"
    print(f"| #{pr['pr']} | {title} | {cell} |")
PY
