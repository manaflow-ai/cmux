set -o pipefail; cd cmux-tui
echo "== restored"; cargo test -p cmux-tui --test it -- program_resume::a_restored_shell program_resume::records_survive 2>&1 | grep -E "^test |test result|^error|panicked|left|right" | head -30
echo "== clippy"; cargo clippy --no-deps -p cmux-tui --tests 2>&1 | grep -A4 -E "^(error|warning)" | grep -B1 -A3 "program_resume.rs" | head
git apply -R ../zoe-full.patch && echo reversed
echo "== base shell tests"; cargo test -p cmux-tui-core --lib -- shell_integration::fork_count shell_integration::prompt_redraw 2>&1 | grep -E "FAILED|test result|^error"; echo DONE4C
