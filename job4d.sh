set -o pipefail; cd cmux-tui
git apply -R ../zoe-old.patch && echo reversed; git diff --stat | tail -1
echo "== base shell tests"; cargo test -p cmux-tui-core --lib -- shell_integration::fork_count shell_integration::prompt_redraw 2>&1 | grep -E "^test |test result|^error|panicked"; echo DONE4D
