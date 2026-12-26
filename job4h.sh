set -o pipefail; [ -f zoe-src-only.txt ] || { echo "NO PATCH"; exit 98; }
F='^ +(Compiling|Downloaded|Checking|Fresh)|^warning|^ +(\||=|-->|[0-9]+ \|)|^[0-9]+ [|+-]|^help'
both() { echo "== $1, restored"; (cd cmux-tui; cargo test -p cmux-tui --test it -- program_resume::a_restored_shell 2>&1 | grep -vE "$F" | tail -25)
for i in 1 2; do echo "== $1, shell $i, load $(cut -d' ' -f1-3 /proc/loadavg) of $(nproc)"; (cd cmux-tui; cargo test -p cmux-tui-core --lib -- shell_integration::fork_count shell_integration::prompt_redraw 2>&1 | grep -E "^test |test result|unstable baseline|integrated shell forked|not one prompt" | cut -c1-260); done; }
both changed
git apply -R zoe-src-only.txt || { echo "UNDO FAILED"; exit 99; }; [ -e cmux-tui/crates/cmux-process/src/agent_env.rs ] && { echo "STILL THERE"; exit 99; }; echo reversed
both base; echo DONE4H
