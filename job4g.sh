set -o pipefail; cd cmux-tui; F='^ +(Compiling|Downloaded|Checking|Fresh)|^warning|^ +(\||=|-->|[0-9]+ \|)|^[0-9]+ \|'
S='cargo test -p cmux-tui-core --lib -- shell_integration::fork_count shell_integration::prompt_redraw'
echo "== changed, shell"; $S 2>&1 | grep -vE "$F" | tail -90
echo "== changed, restored"; cargo test -p cmux-tui --test it -- program_resume::a_restored_shell 2>&1 | grep -vE "$F" | tail -40
git apply -R ../zoe-full.txt && echo reversed; echo "== base, shell, same machine"; $S 2>&1 | grep -E "^test |test result"; echo DONE4G
