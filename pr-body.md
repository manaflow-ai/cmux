Shared Swift Linux tests currently fetch the complete repository even though the shared package job needs one package and the manifests and CI scripts used by its cache and test setup. This change gives only the shared matrix group a non-cone sparse checkout that includes that package, all existing cache-key manifests, and the required scripts. The retry checkout remains full so a sparse checkout failure still has the existing fallback.

> “ok keep looking for things to improve”

Targeted validation:
- `python3 scripts/cmux-next/prepush-gate.py`
- Offline sparse checkout of `ef260b2ea83f68df5807a9764f099dee26bac8b6`, confirming the shared package and all 65 cache-key manifest/script inputs are present.
- Workflow assertions and `git diff --check`.

🤖 Generated with [Codex](https://openai.com/codex)

Agent session: [agent session](https://cmux.com/deeplink/agent?id=aid-fb255b353fb48ade554f&model=gpt-6-sol)
