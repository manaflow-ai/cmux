# cmux-next.yml: step "Key the React Compiler cache"

Moved out of `.github/workflows/cmux-next.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

The React Compiler's output (CMUX_VITE_TRANSFORM_CACHE, webviews/reactCompiler.mjs and
scripts/agent-pane/reactCompilerPlugin.mjs), the pattern cmux-tui-build-package.yml uses for the pane.
Without it every run compiled ~1540 functions cold: the agent pane bundle alone took ~9 of the
job's 15-20 minutes on a cmux-linux runner, so these jobs were cancelled at timeout-minutes.
Entries are keyed by each file's exact source, so an old cache is never wrong, only partly used.
A 6-hour bucket; the pane build's own cache (agent-pane-compiler-v1) is the fallback seed.
Best effort: a miss is the cold build every run had.
