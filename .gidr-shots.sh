set -eu
cd webviews && bun run gallery:build && cd ..
python3 - > /tmp/m.json <<'PY'
import json
print(json.dumps([{"id":f"github-id-resolve--{v}--{s}","path_or_url":"frame.html","params":{"entry":"agent-pane.github-id-resolve","variant":v,"locale":"en","theme":"Apple System Colors","colorScheme":s,"width":640,"height":300}} for v in ["before","after","both"] for s in ["light","dark"]]))
PY
CMUX_GALLERY_IN_VM=1 bun scripts/gallery-matrix/runner.ts --manifest /tmp/m.json --gallery-dir webviews/dist/gallery --output-dir "$FAST_CHECKS_OUT" --engines chromium
ls -R "$FAST_CHECKS_OUT" | head -40
